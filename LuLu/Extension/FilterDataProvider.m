//
//  FilterDataProvider.m
//  LuLu
//
//  Created by Patrick Wardle on 8/1/20.
//  Copyright (c) 2020 Objective-See. All rights reserved.
//

#import "Rule.h"
#import "Rules.h"
#import "Alerts.h"
#import "consts.h"
#import "GrayList.h"
#import "BlockOrAllowList.h"
#import "utilities.h"
#import "Preferences.h"
#import "XPCUserProto.h"
#import "FilterDataProvider.h"

//verdicts
typedef NS_ENUM(NSInteger, FlowVerdict) {
    kFlowVerdictAllow,
    kFlowVerdictBlock,
    kFlowVerdictPause,      // new alert shown, waiting for user
    kFlowVerdictRelated,    // another alert already shown for this process
};

/* GLOBALS */

//alerts
extern Alerts* alerts;

//log handle
extern os_log_t logHandle;

//rules
extern Rules* rules;

//filter data provider obj
extern FilterDataProvider* provider;

//preferences
extern Preferences* preferences;

//allow list
extern BlockOrAllowList* allowList;

//block list
extern BlockOrAllowList* blockList;

@implementation FilterDataProvider

@synthesize cache;
@synthesize grayList;

//init
-(id)init
{
    //super
    self = [super init];
    if(nil != self)
    {
        //init cache
        cache = [[NSCache alloc] init];
        
        //set cache limit
        self.cache.countLimit = 2048;
        
        //init gray list
        grayList = [[GrayList alloc] init];
        
        //alloc related flows
        self.relatedFlows = [NSMutableDictionary dictionary];

        //save global handle
        // allows the XPC listener to resume held flows when the client goes away
        provider = self;

        //start timer to reap flows of terminated processes
        // a process can exit while its alert is pending; its paused flows would otherwise be held forever
        __weak typeof(self) weakSelf = self;
        self.reapTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
        dispatch_source_set_timer(self.reapTimer, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), 60 * NSEC_PER_SEC, 10 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(self.reapTimer, ^{
            [weakSelf reapDeadFlows];
        });
        dispatch_resume(self.reapTimer);
    }

    return self;
}

//start filter
-(void)startFilterWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    
    //rules
    NSMutableArray<NEFilterRule*>* rules = nil;

    //network rules
    NENetworkRule* anyOutboundRule = nil;
    NENetworkRule* loopbackRule4 = nil;
    NENetworkRule* loopbackRule6 = nil;

    //filter settings
    NEFilterSettings* filterSettings = nil;

    //log msg
    os_log_debug(logHandle, "%s", __PRETTY_FUNCTION__);

    //init rules array
    rules = [NSMutableArray array];

    //Rule 1:
    // IPv4 loopback (127.0.0.0/8), any port
    NWHostEndpoint* loopback4 = [NWHostEndpoint endpointWithHostname:@"127.0.0.0" port:@"0"];
    loopbackRule4 = [[NENetworkRule alloc] initWithRemoteNetwork:loopback4
                                                   remotePrefix:8
                                                    localNetwork:nil
                                                     localPrefix:0
                                                        protocol:NENetworkRuleProtocolAny
                                                       direction:NETrafficDirectionOutbound];
    [rules addObject:[[NEFilterRule alloc] initWithNetworkRule:loopbackRule4 action:NEFilterActionFilterData]];

    //Rule 2:
    // IPv6 loopback (::1/128), any port
    NWHostEndpoint* loopback6 = [NWHostEndpoint endpointWithHostname:@"::1" port:@"0"];
    loopbackRule6 = [[NENetworkRule alloc] initWithRemoteNetwork:loopback6
                                                   remotePrefix:128
                                                    localNetwork:nil
                                                     localPrefix:0
                                                        protocol:NENetworkRuleProtocolAny
                                                       direction:NETrafficDirectionOutbound];
    [rules addObject:[[NEFilterRule alloc] initWithNetworkRule:loopbackRule6 action:NEFilterActionFilterData]];

    //Rule 3:
    // any/all outbound traffic (non-loopback)
    anyOutboundRule = [[NENetworkRule alloc] initWithRemoteNetwork:nil
                                                     remotePrefix:0
                                                      localNetwork:nil
                                                       localPrefix:0
                                                          protocol:NENetworkRuleProtocolAny
                                                         direction:NETrafficDirectionOutbound];
    [rules addObject:[[NEFilterRule alloc] initWithNetworkRule:anyOutboundRule action:NEFilterActionFilterData]];

    //init filter settings
    filterSettings = [[NEFilterSettings alloc] initWithRules:rules defaultAction:NEFilterActionAllow];

    //apply rules
    [self applySettings:filterSettings completionHandler:^(NSError * _Nullable error) {

        //error?
        if(nil != error) os_log_error(logHandle, "ERROR: failed to apply filter settings: %{public}@", error);
        
        //log msg
        else os_log(logHandle, "filter started");

        //call completion handler
        completionHandler(error);
    }];

    return;
}

//stop filter
-(void)stopFilterWithReason:(NEProviderStopReason)reason completionHandler:(void (^)(void))completionHandler {
    
    //log msg
    os_log(logHandle, "stopping filter (reason: %ld)", (long)reason);
    
    //extra dbg info
    if(NEProviderStopReasonUserInitiated == reason)
    {
        //log msg
        os_log_debug(logHandle, "reason: NEProviderStopReasonUserInitiated");
    }

    //stop the reap timer
    if(nil != self.reapTimer)
    {
        //cancel & release
        dispatch_source_cancel(self.reapTimer);
        self.reapTimer = nil;
    }

    //resume (allow) any still held/paused flows
    [self resumeFlowsForKey:nil verdict:[NEFilterNewFlowVerdict allowVerdict]];

    //required
    completionHandler();
    
    //exit
    // the system expects a (system) extension to exit once its filter is stopped: otherwise it's flagged as
    // failed and lingers, which can break the XPC (mach) service registration of the next (upgraded) version
    // ...the system will (re)launch us when the filter is (re)enabled
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        
        //log msg
        os_log(logHandle, "filter stopped, exiting");
        
        //bye
        exit(0);
    });
    
    return;
}

//Paused flows must also pass a strict policy added while an alert was open.
-(void)resumeFlow:(NEFilterFlow*)flow withVerdict:(NEFilterVerdict*)verdict
{
    if( (nil != flow) &&
        ([flow isKindOfClass:[NEFilterSocketFlow class]]) &&
        (YES != [preferences.preferences[PREF_IS_DISABLED] boolValue]) )
    {
        Process* process = [self.cache objectForKey:flow.sourceAppAuditToken];
        if( (nil == process) &&
            (YES == [rules hasActiveStrictRules]) ) process = [self createProcess:flow];
        NSNumber* decision = [rules strictDecisionForAuditToken:flow.sourceAppAuditToken process:process flow:(NEFilterSocketFlow*)flow];
        if( (nil != decision) &&
            (RULE_STATE_BLOCK == decision.intValue) ) verdict = [NEFilterNewFlowVerdict dropVerdict];
    }
    [super resumeFlow:flow withVerdict:verdict];
}

//handle flow
-(NEFilterNewFlowVerdict *)handleNewFlow:(NEFilterFlow *)flow {
    
    //socket flow
    NEFilterSocketFlow* socketFlow = nil;
    
    //remote endpoint
    NWHostEndpoint* remoteEndpoint = nil;
    
    //verdict
    NEFilterNewFlowVerdict* verdict = nil;
    
    //log msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //init verdict to allow
    verdict = [NEFilterNewFlowVerdict allowVerdict];

    //An unavailable preferences file must not bypass an active strict policy.
    if( (0 == preferences.preferences.count) &&
        ([flow isKindOfClass:[NEFilterSocketFlow class]]) &&
        (NETrafficDirectionOutbound == ((NEFilterSocketFlow*)flow).direction) &&
        (YES == [rules hasActiveStrictRules]) )
    {
        Process* process = [self.cache objectForKey:flow.sourceAppAuditToken];
        if(nil == process) process = [self createProcess:flow];
        NSNumber* decision = [rules strictDecisionForAuditToken:flow.sourceAppAuditToken process:process flow:(NEFilterSocketFlow*)flow];
        if( (nil != decision) &&
            (RULE_STATE_BLOCK == decision.intValue) ) verdict = [NEFilterNewFlowVerdict dropVerdict];
    }
    
    //no prefs (yet) or disabled
    // just allow the flow (don't block)
    if( (0 == preferences.preferences.count) ||
        (YES == [preferences.preferences[PREF_IS_DISABLED] boolValue]) )
    {
        //dbg msg
        os_log_debug(logHandle, "no prefs (yet) || disabled, so allowing flow");
        
        //bail
        goto bail;
    }
    
    //typecast
    socketFlow = (NEFilterSocketFlow*)flow;
    
    //log msg
    //os_log_debug(logHandle, "flow: %{public}@", flow);
    
    //extract remote endpoint
    remoteEndpoint = (NWHostEndpoint*)socketFlow.remoteEndpoint;
    
    //log msg
    os_log_debug(logHandle, "remote endpoint: %{public}@ / url: %{public}@", remoteEndpoint, flow.URL);
    
    //ignore non-outbound traffic
    // even though we init'd `NETrafficDirectionOutbound`, sometimes get inbound traffic :|
    if(NETrafficDirectionOutbound != socketFlow.direction)
    {
        //log msg
        os_log_debug(logHandle, "ignoring non-outbound traffic (direction: %ld)", (long)socketFlow.direction);
           
        //bail
        goto bail;
    }
    
    //process flow
    // determine verdict/deliver alert
    switch([self processEvent:flow]) {
            
        //allow
        case kFlowVerdictAllow:
            os_log_debug(logHandle, "verdict: allow");
            verdict = [NEFilterNewFlowVerdict allowVerdict];
            break;
        
        //block
        case kFlowVerdictBlock:
            os_log_debug(logHandle, "verdict: block");
            verdict = [NEFilterNewFlowVerdict dropVerdict];
            break;
            
        //pause
        case kFlowVerdictPause:
            os_log_debug(logHandle, "verdict: pause");
            verdict = [NEFilterNewFlowVerdict pauseVerdict];
            break;
            
        //related
        // pause & save
        case kFlowVerdictRelated:
        {
            os_log_debug(logHandle, "verdict: related");
            
            verdict = [NEFilterNewFlowVerdict pauseVerdict];
            
            //save as related flow
            Process* process = [self.cache objectForKey:flow.sourceAppAuditToken];
            if(process) {
                [self addRelatedFlow:process.key flow:socketFlow];

                //alert answered (& queue drained) in the meantime?
                // pull the flow back & re-evaluate it, else it would sit paused, w/ nothing left to drain it
                // note: it's not been paused yet (no verdict returned), so can't go thru 'processRelatedFlow:' (which resumes)
                if(YES != [alerts isRelated:process])
                {
                    //flag
                    BOOL held = NO;

                    //pull from queue
                    // unless something else already grabbed it
                    @synchronized(self.relatedFlows)
                    {
                        held = [self.relatedFlows[process.key] containsObject:socketFlow];
                        if(YES == held) [self removeRelatedFlow:socketFlow forKey:process.key];
                    }

                    //re-evaluate
                    if(YES == held) return [self handleNewFlow:flow];
                }
            }
            //no process
            // just allow
            else {
                verdict = [NEFilterNewFlowVerdict allowVerdict];
            }
            
            break;
        }
    }
    
    //log msg
    os_log_debug(logHandle, "verdict: %{public}@", verdict);
    
bail:
        
    return verdict;
}

//no user/client to show an alert to
// allow the flow, but create a (passive) rule so the user can review it later
// note: used by every alert-requiring path, so a flow is never left paused w/ no one to answer
-(FlowVerdict)allowNoClient:(Process*)process
{
    //rule info
    NSMutableDictionary* info = nil;

    //dbg msg
    os_log_debug(logHandle, "no active user or no connected client, will allow (and create rule)...");

    //init info for (passive allow) rule
    info = [@{KEY_PATH:process.path, KEY_ACTION:@RULE_STATE_ALLOW, KEY_TYPE:@RULE_TYPE_PASSIVE} mutableCopy];

    //add process cs info?
    if(nil != process.csInfo) info[KEY_CS_INFO] = process.csInfo;

    //create and add rule
    // note: no 'rulesChanged' broadcast — there's no connected client to receive it;
    //       the rule is saved and picked up when the client (re)connects & fetches rules
    if(YES != [rules add:[[Rule alloc] init:info] save:YES])
    {
        //err msg
        os_log_error(logHandle, "ERROR: failed to add rule for %{public}@", info[KEY_PATH]);
    }

    //set flag (once)
    // so when the client (re)connects, it can tell the user to review such rules
    else if(YES != [preferences.preferences[PREF_AWAY_RULES] boolValue])
    {
        [preferences update:@{PREF_AWAY_RULES:@YES} replace:NO];
    }

    return kFlowVerdictAllow;
}

//process a network out event from the network extension (OS)
// if there is no matching rule, will tell client to show alert
-(FlowVerdict)processEvent:(NEFilterFlow*)flow {

    //process obj
    Process* process = nil;
    
    //matching rule obj
    Rule* matchingRule = nil;
    
    //console user
    NSString* consoleUser = nil;
    
    //rule info
    NSMutableDictionary* info = nil;
    
    //default to allow (on errors, etc)
    FlowVerdict verdict = kFlowVerdictAllow;

    //Check observed strict ancestry before any process lookup or auto-allow path.
    NSNumber* strictDecision = [rules strictDecisionForAuditToken:flow.sourceAppAuditToken process:nil flow:(NEFilterSocketFlow*)flow];
    if( (nil != strictDecision) &&
        (RULE_STATE_BLOCK == strictDecision.intValue) ) return kFlowVerdictBlock;
    
    //(ext) install date
    static NSDate* installDate = nil;
    
    //token
    static dispatch_once_t onceToken = 0;
    
    //grab console user
    consoleUser = getConsoleUser();

    //pid
    // extracted from flow's audit token
    pid_t pid = 0;

    //extract pid
    // note: 'audit_token_to_pid' is just a field accessor (can't fail), so only call it on a well-formed token
    if(sizeof(audit_token_t) == flow.sourceAppAuditToken.length)
    {
        //extract
        pid = audit_token_to_pid(*(audit_token_t*)flow.sourceAppAuditToken.bytes);
    }

    //CHECK:
    // kernel (pid: 0) flow ...allow
    if(0 == pid)
    {
        //log msg
        os_log(logHandle, "flow originated from kernel (pid: 0), allowing: %{public}@", ((NEFilterSocketFlow*)flow).remoteEndpoint);

        //bail
        goto bail;
    }

    //CHECK:
    // process already exited (or zombie'd)? ...deny
    // unless the flow was created on its behalf by a (still running) system process, e.g. mDNSResponder (see #920)
    // as that socket belongs to the delegate & outlives the app (and is shared!), so dropping it would break it for everybody
    if(YES != isAlive(pid))
    {
        //delegated? allow
        // ...or loopback, when 'allow localhost' is set (socket may live on in a child, see #964)
        if( (YES == [self isDelegated:flow]) ||
            (YES == [self isAllowedLocalhost:flow]) )
        {
            //bail
            // verdict defaults to allow
            goto bail;
        }

        //dbg msg
        os_log_debug(logHandle, "process %d has exited, DENYING flow", pid);

        //block
        verdict = kFlowVerdictBlock;
        goto bail;
    }

    //check cache for process
    process = [self.cache objectForKey:flow.sourceAppAuditToken];
    if(!process) {

        os_log_debug(logHandle, "no process found in cache, will create");

        //create
        // also adds to cache
        process = [self createProcess:flow];
    }

    //in cache
    else
    {
        //dbg msg
        os_log_debug(logHandle, "found process object in cache: %{public}@ (pid: %d)", process.path, process.pid);
    }

    //sanity check
    // couldn't create process obj?
    if(nil == process)
    {
        //process exited mid-lookup?
        // same as above: allow if delegated, otherwise deny
        if(YES != isAlive(pid))
        {
            //delegated? allow
            // ...or loopback, when 'allow localhost' is set
            if( (YES == [self isDelegated:flow]) ||
                (YES == [self isAllowedLocalhost:flow]) )
            {
                //bail
                // verdict defaults to allow
                goto bail;
            }

            //dbg msg
            os_log_debug(logHandle, "process %d exited during lookup, DENYING flow", pid);

            //block
            verdict = kFlowVerdictBlock;
            goto bail;
        }

        //err msg
        // process is alive, but still couldn't be examined ...fail open
        os_log_error(logHandle, "ERROR: failed to create process for flow (pid: %d), will allow: %{public}@", pid, ((NEFilterSocketFlow*)flow).remoteEndpoint);

        //bail
        goto bail;
    }

    strictDecision = [rules strictDecisionForAuditToken:flow.sourceAppAuditToken process:process flow:(NEFilterSocketFlow*)flow];
    if( (nil != strictDecision) &&
        (RULE_STATE_BLOCK == strictDecision.intValue) )
    {
        verdict = kFlowVerdictBlock;
        goto bail;
    }
        
    //CHECK:
    // different logged in user?
    // just allow flow, as we don't want to block their traffic
    if( (nil != consoleUser) && (nil != alerts.consoleUser) &&
        (YES != [alerts.consoleUser isEqualToString:consoleUser]) )
    {
        //dbg msg
        os_log_debug(logHandle, "current console user '%{public}@', is different than '%{public}@', so allowing flow: %{public}@", consoleUser, alerts.consoleUser, ((NEFilterSocketFlow*)flow).remoteEndpoint);
        
        //all set
        goto bail;
    }
    
    //CHECK:
    // client in (full) block mode? ...block!
    // unless there is an allow list set, which we'll check
    if(YES == [preferences.preferences[PREF_BLOCK_MODE] boolValue])
    {
        //but allow list set?
        if( (YES == [preferences.preferences[PREF_USE_ALLOW_LIST] boolValue]) &&
            (YES == [allowList isMatch:(NEFilterSocketFlow*)flow]) )
        {
            //dbg msg
            os_log_debug(logHandle, "client in block mode, but flow matches item in allow list, so allowing");
                
            //allow
            verdict = kFlowVerdictAllow;
                
            //all set
            goto bail;
        }
        
        //dbg msg
        os_log_debug(logHandle, "client in block mode (and item not on allow list), so disallowing %d/%{public}@", process.pid, process.binary.name);
        
        //deny
        verdict = kFlowVerdictBlock;
        
        //all set
        goto bail;
    }
        
    //CHECK:
    // client using (global) block list
    if( (YES == [preferences.preferences[PREF_USE_BLOCK_LIST] boolValue]) &&
        (0 != [preferences.preferences[PREF_BLOCK_LIST] length]) )
    {
        //dbg msg
        os_log_debug(logHandle, "client is using block list '%{public}@' (%lu items) ...will check for match", preferences.preferences[PREF_BLOCK_LIST], (unsigned long)blockList.items.count);
        
        //match in block list?
        if(YES == [blockList isMatch:(NEFilterSocketFlow*)flow])
        {
            //dbg msg
            os_log_debug(logHandle, "flow matches item in block list, so denying");
            
            //deny
            verdict = kFlowVerdictBlock;
            
            //all set
            goto bail;
        }
        //dbg msg
        else os_log_debug(logHandle, "remote endpoint/URL not on block list...");
    }
    
    //An explicit strict exception has passed the global block checks.
    if(nil != strictDecision)
    {
        verdict = kFlowVerdictAllow;
        goto bail;
    }

    //CHECK:
    // client using (global) allow list
    if( (YES == [preferences.preferences[PREF_USE_ALLOW_LIST] boolValue]) &&
        (0 != [preferences.preferences[PREF_ALLOW_LIST] length]) )
    {
        //dbg msg
        os_log_debug(logHandle, "client is using allow list '%{public}@' (%lu items) ...will check for match", preferences.preferences[PREF_ALLOW_LIST], (unsigned long)allowList.items.count);
        
        //match in allow list?
        if(YES == [allowList isMatch:(NEFilterSocketFlow*)flow])
        {
            //dbg msg
            os_log_debug(logHandle, "flow matches item in allow list, so allowing");
            
            //allow
            verdict = kFlowVerdictAllow;
            
            //all set
            goto bail;
        }
        
        //dbg msg
        else os_log_debug(logHandle, "remote endpoint/URL not on allow list...");
    }
    
    //CHECK:
    // allow localhost enabled?
    if([preferences.preferences[PREF_ALLOW_LOCALHOST] boolValue])
    {
        NEFilterSocketFlow* socketFlow = (NEFilterSocketFlow*)flow;
        NWHostEndpoint* remoteEndpoint = (NWHostEndpoint*)socketFlow.remoteEndpoint;
        
        //localhost?
        if([self isLocalhostHostname:remoteEndpoint.hostname]) {
            
            os_log_debug(logHandle, "localhost allowed (preferences), so allowing loopback to %{public}@", remoteEndpoint);
            
            //allow
            verdict = kFlowVerdictAllow;
            
            //all set
            goto bail;
        }
    }
    
    //CHECK:
    // check for existing rule
    
    //existing rule for process?
    matchingRule = [rules find:process flow:(NEFilterSocketFlow*)flow];
    if(nil != matchingRule)
    {
        //dbg msg
        os_log_debug(logHandle, "found matching rule for %d/%{public}@: %{public}@", process.pid, process.binary.name, matchingRule);
        
        //matching rule !global/!directory?
        // add its 'external' path (as might be different than original)
        if( (YES != matchingRule.isGlobal.boolValue) &&
            (YES != matchingRule.isDirectory.boolValue) )
        {
            //add path
            if(nil != process.path)
            {
                //add (synchronized accessor)
                [rules addPath:process.path forKey:process.key];
            }
        }
        
        //deny?
        // otherwise will default to allow
        if(RULE_STATE_BLOCK == matchingRule.action.intValue)
        {
            //dbg msg
            os_log_debug(logHandle, "setting verdict to: BLOCK");

            //deny
            verdict = kFlowVerdictBlock;

            //...unless 'allow DNS traffic' is set and this is DNS the resolver is doing on the app's behalf
            // dropping it would kill the resolver's shared socket (see #920) ...the app's own connections stay blocked
            if( (YES == [preferences.preferences[PREF_ALLOW_DNS] boolValue]) &&
                (YES == [self isResolverDNS:flow]) )
            {
                //dbg msg
                os_log_debug(logHandle, "...but 'allow DNS traffic' is set and this is resolver DNS on the app's behalf, so allowing");

                //allow
                verdict = kFlowVerdictAllow;
            }
        }
        //allow (msg)
        else os_log_debug(logHandle, "rule says: ALLOW");
    
        //all set
        goto bail;
    }

    /* NO MATCHING RULE FOUND */

    //dbg msg
    os_log_debug(logHandle, "no (saved) rule found for %d/%{public}@", process.pid, process.binary.name);

    //CHECK:
    // client in passive mode?
    // take action based on user's settting ...allow/block
    if(YES == [preferences.preferences[PREF_PASSIVE_MODE] boolValue])
    {
        //dbg msg
        os_log_debug(logHandle, "client in passive mode...");
        
        //user action: allow?
        if(PREF_PASSIVE_MODE_ALLOW == [preferences.preferences[PREF_PASSIVE_MODE_ACTION] integerValue])
        {
            //dbg msg
            os_log_debug(logHandle, "passive mode: action is 'allow', so allowing %d/%{public}@", process.pid, process.binary.name);
            
            //allow
            verdict = kFlowVerdictAllow;
        }
        
        //user action: block?
        else
        {
            //dbg msg
            os_log_debug(logHandle, "passive mode: action is 'block', so blocking %d/%{public}@", process.pid, process.binary.name);

            //block
            verdict = kFlowVerdictBlock;

            //...unless 'allow DNS traffic' is set and this is DNS the resolver is doing on the app's behalf (see #920)
            if( (YES == [preferences.preferences[PREF_ALLOW_DNS] boolValue]) &&
                (YES == [self isResolverDNS:flow]) )
            {
                //dbg msg
                os_log_debug(logHandle, "passive mode: ...but this is resolver DNS on the app's behalf, so allowing");

                //allow
                verdict = kFlowVerdictAllow;
            }
        }
        
        //create rule?
        if(PREF_PASSIVE_MODE_RULES_YES == [preferences.preferences[PREF_PASSIVE_MODE_RULES] integerValue])
        {
            //dbg msg
            os_log_debug(logHandle, "passive mode: create rules is set, so creating rule for new connection");
            
            //extract remote endpoint information
            NWHostEndpoint* remoteEndpoint = (NWHostEndpoint*)((NEFilterSocketFlow*)flow).remoteEndpoint;
            
            //init info for rule creation with specific endpoint information
            info = [@{KEY_PATH:process.path, KEY_TYPE:@RULE_TYPE_PASSIVE} mutableCopy];
            
            //get best hostname (prioritizes domain names over IP addresses)
            NSString* bestHostname = [self getBestHostnameFromFlow:(NEFilterSocketFlow*)flow];
            
            //add endpoint address (hostname) if available
            if(0!= bestHostname.length) {
                info[KEY_ENDPOINT_ADDR] = bestHostname;
            } else {
                info[KEY_ENDPOINT_ADDR] = VALUE_ANY;
            }
            
            //add endpoint port if available
            if(0 != remoteEndpoint.port.length) {
                info[KEY_ENDPOINT_PORT] = remoteEndpoint.port;
            } else {
                info[KEY_ENDPOINT_PORT] = VALUE_ANY;
            }
            
            //add protocol if available
            if(((NEFilterSocketFlow*)flow).socketProtocol > 0)
            {
                info[KEY_PROTOCOL] = [NSNumber numberWithInt:((NEFilterSocketFlow*)flow).socketProtocol];
            }

            //add process cs info?
            if(nil != process.csInfo) info[KEY_CS_INFO] = process.csInfo;
            
            //add action: allow
            if(PREF_PASSIVE_MODE_ALLOW == [preferences.preferences[PREF_PASSIVE_MODE_ACTION] integerValue])
            {
                //dbg msg
                os_log_debug(logHandle, "passive mode: creating rule with 'allow'");
                
                //allow
                info[KEY_ACTION] = @RULE_STATE_ALLOW;
            }
            //add action: block
            else
            {
                //dbg msg
                os_log_debug(logHandle, "passive mode: creating rule with 'block'");
                
                //block
                info[KEY_ACTION] = @RULE_STATE_BLOCK;
            }
            
            //create and add rule
            if(YES != [rules add:[[Rule alloc] init:info] save:YES])
            {
                //err msg
                os_log_error(logHandle, "ERROR: failed to add (passive) rule for %{public}@", info[KEY_PATH]);
                 
                //bail
                goto bail;
            }
            
            //tell user rules changed
            [alerts.xpcUserClient rulesChanged];
        }
        //no rule creation needed
        else
        {
            //dbg msg
            os_log_debug(logHandle, "passive mode: create rules is not set...");
        }
        
        //all set
        goto bail;
    }
    
    //dbg msg
    os_log_debug(logHandle, "client not in passive mode...");

    //CHECK:
    // 'allow dns traffic' pref set?
    // really, just any UDP traffic over port 53
    // note: checked first (before graylist, related alerts, etc.) as it's protocol/port based, so process-agnostic
    if(YES == [preferences.preferences[PREF_ALLOW_DNS] boolValue])
    {
        //dbg msg
        os_log_debug(logHandle, "'allow DNS traffic' is enabled, so checking port/protocol");

        //check proto (UDP) and port (53)
        if( (IPPROTO_UDP == ((NEFilterSocketFlow*)flow).socketProtocol) &&
            (YES == [((NWHostEndpoint*)((NEFilterSocketFlow*)flow).remoteEndpoint).port isEqualToString:@"53"]) )
        {
            //dbg msg
            os_log_debug(logHandle, "protocol is 'UDP' and port is '53', (so likely DNS traffic) ...will allow" );

            //allow
            verdict = kFlowVerdictAllow;

            //done
            goto bail;
        }
    }

    //CHECK:
    // there is related alert shown (i.e. for same process)
    // save this flow, as only want to process once user responds to first alert
    if(YES == [alerts isRelated:process])
    {
        //dbg msg
        os_log_debug(logHandle, "an alert is shown for process %d/%{public}@, so holding off delivering for now...", process.pid, process.binary.name);
        
        //related
        // will pause
        verdict = kFlowVerdictRelated;
        
        //bail
        goto bail;
    }
    
    //dbg msg
    os_log_debug(logHandle, "no related alert, currently shown...");

    //can we actually show an alert?
    // need a logged-in user AND a connected client; if not, alert-requiring paths below
    // allow + create a passive rule instead of pausing a flow no one can answer
    BOOL canAlert = ( (nil != consoleUser) &&
                      (YES == [alerts.xpcUserClient isConnected]) );

    //CHECK:
    // Apple process and 'PREF_ALLOW_APPLE' is set? Allow
    // Unless:
    //  a) Its on the 'graylist' (e.g. curl) as these can be (ab)used by malware
    //  b) There are other rules for this same process (even though they didn't match)
    if(YES == [preferences.preferences[PREF_ALLOW_APPLE] boolValue])
    {
        //dbg msg
        os_log_debug(logHandle, "'Allow Apple' preference is set, will check if is an Apple binary");
        
        //signed by Apple?
        if(Apple == [process.csInfo[KEY_CS_SIGNER] intValue])
        {
            //dbg msg
            os_log_debug(logHandle, "is an Apple binary...");
            
            //graylisted item?
            // pause and alert user (or, if no client, allow + create a passive rule)
            if(YES == [self.grayList isGrayListed:process])
            {
                //no user/client to prompt?
                // allow + create rule, so the flow isn't left paused w/ no one to answer
                if(NO == canAlert)
                {
                    verdict = [self allowNoClient:process];
                    goto bail;
                }

                //dbg msg
                os_log_debug(logHandle, "while signed by apple, %d/%{public}@ is gray listed, so will alert", process.pid, process.binary.name);

                //pause
                verdict = kFlowVerdictPause;

                //create/deliver alert
                [self alert:(NEFilterSocketFlow*)flow process:process];
            }
            //other rules for this process?
            else if(0 != [rules ruleCountForKey:process.key])
            {
                //no user/client to prompt?
                // allow + create rule, so the flow isn't left paused w/ no one to answer
                if(NO == canAlert)
                {
                    verdict = [self allowNoClient:process];
                    goto bail;
                }

                //dbg msg
                os_log_debug(logHandle, "while signed by apple, %d/%{public}@ has other (non-matching) rules, so will alert", process.pid, process.binary.name);

                //pause
                verdict = kFlowVerdictPause;

                //create/deliver alert
                [self alert:(NEFilterSocketFlow*)flow process:process];
            }
            //otherwise its a apple binary
            // not on graylist and w/ no other rules, so allow
            else
            {
                //dbg msg
                os_log_debug(logHandle, "due to preferences, allowing (non-graylisted) apple process %d/%{public}@", process.pid, process.path);
                
                //init for (rule) info
                // type: apple, action: allow
                info = [@{KEY_PATH:process.path, KEY_ACTION:@RULE_STATE_ALLOW, KEY_TYPE:@RULE_TYPE_APPLE} mutableCopy];
                
                //add process cs info
                if(nil != process.csInfo)
                {
                    //add
                    info[KEY_CS_INFO] = process.csInfo;
                }
                
                //add key
                info[KEY_KEY] = process.key;
                
                //add/save
                if(YES != [rules add:[[Rule alloc] init:info] save:YES])
                {
                    //err msg
                    os_log_error(logHandle, "ERROR: failed to add rule");
                    
                    //bail
                    goto bail;
                }
                
                //tell user rules changed
                [alerts.xpcUserClient rulesChanged];
            }
            
            //all set
            goto bail;
            
        } //signed by apple
    }
    //dbg msg
    else
    {
        //dbg msg
        os_log_debug(logHandle, "'Allow Apple' preference not set, so skipped 'Is Apple' check");
    }
    
    //'allow installed' check
    // if preference is enabled, item is 3rd-party, internal, and hasn't had its CS changed ...allow!
    if( (YES == [preferences.preferences[PREF_ALLOW_INSTALLED] boolValue]) &&
        (Apple != [process.csInfo[KEY_CS_SIGNER] intValue]) )
    {
        //only check internal processes
        // so, like ignore ones from DMGs, external drives, etc.
        if(YES == isInternalProcess(process.path))
        {
            //app date
            NSDate* date = nil;
            
            //dbg msg
            os_log_debug(logHandle, "3rd-party (internal) app, plus 'PREF_ALLOW_INSTALLED' is set...");
            
            //only once
            // get install date
            dispatch_once(&onceToken, ^{
                
                //get LuLu's install date
                installDate = preferences.preferences[PREF_INSTALL_TIMESTAMP];
                
                //dbg msg
                os_log_debug(logHandle, "LuLu's install date: %{public}@", installDate);
                
            });
            
            //get item's date added
            date = dateAdded(process.path);
            if( (nil != date) &&
                (NSOrderedAscending == [date compare:installDate]) )
            {
                //dbg msg
                os_log_debug(logHandle, "3rd-party item was installed prior (%@) to LuLu (%@), allowing & adding rule", date, installDate);
                
                //init info for rule creation
                info = [@{KEY_PATH:process.path, KEY_ACTION:@RULE_STATE_ALLOW, KEY_TYPE:@RULE_TYPE_BASELINE} mutableCopy];
                
                //add process cs info
                if(nil != process.csInfo)
                {
                    info[KEY_CS_INFO] = process.csInfo;
                }
                
                //create and add rule
                if(YES != [rules add:[[Rule alloc] init:info] save:YES])
                {
                    //err msg
                    os_log_error(logHandle, "ERROR: failed to add rule for %{public}@", info[KEY_PATH]);
                     
                    //bail
                    goto bail;
                }
                
                //tell user rules changed
                [alerts.xpcUserClient rulesChanged];
                
                //all set
                goto bail;
            }
            //newer
            else
            {
                //dbg msg
                os_log_debug(logHandle, "3rd-party item date (%@), is after LuLu's install date (%@)", date, installDate);
            }
        }
        //item is external
        else
        {
            os_log_debug(logHandle, "%{public}@ is external, so skipping 'allow installed' check", process.path);
        }
    }
    
    //allow simulator apps?
    if(YES == [preferences.preferences[PREF_ALLOW_SIMULATOR] boolValue])
    {
        //dbg msg
        os_log_debug(logHandle, "'allow simulator apps' is enabled, so checking process");
        
        //is simulator app?
        if(YES == isSimulatorApp(process.path))
        {
            //dbg msg
            os_log_debug(logHandle, "%{public}@, is an simulator app, so will allow", process.path);
            
            //allow
            verdict = kFlowVerdictAllow;
            
            //done
            goto bail;
        }
    }
    
    //no user/client to show an alert to?
    // allow, but create a rule for review
    if(NO == canAlert)
    {
        verdict = [self allowNoClient:process];
        goto bail;
    }

    //sending to user, so pause!
    verdict = kFlowVerdictPause;
        
    //create/deliver alert
    // note: handles response + next/any related flow
    [self alert:(NEFilterSocketFlow*)flow process:process];
    
bail:
    
    //log msg
    // match on this if you want detailed insight into LuLu's decision
    // log stream --level debug --predicate 'subsystem == "com.objective-see.lulu" && composedMessage BEGINSWITH "[LULU]"'
    os_log_debug(logHandle, "[LULU] PROCESS: %{public}@, FLOW (endpoint): %{public}@, RULE: %{public}@, verdict: %ld", process.path, ((NEFilterSocketFlow*)flow).remoteEndpoint, matchingRule, verdict);

    //blocked?
    // log at default level (so it's persisted)
    if(kFlowVerdictBlock == verdict) os_log(logHandle, "blocked %{public}@ -> %{public}@ (rule: %{public}@)", process.path, ((NEFilterSocketFlow*)flow).remoteEndpoint, matchingRule);

    return verdict;
}

//1. Create and deliver alert
//2. Handle response (and process other shown alerts, etc.)
-(void)alert:(NEFilterSocketFlow*)flow process:(Process*)process
{
    //alert
    NSMutableDictionary* alert = nil;

    //rule
    __block Rule* rule = nil;

    //create alert
    alert = [alerts create:(NEFilterSocketFlow*)flow process:process];

    //dbg msg
    os_log_debug(logHandle, "created alert...");

    //weak refs to break retain cycle:
    // block → self → context → _socketFlows → flow → savedMessageHandler → block
    // (weakFlow is only used for the 'once' case, to resume the specific alerted flow)
    __weak typeof(self) weakSelf = self;
    __weak NEFilterSocketFlow* weakFlow = flow;

    //(process) key
    // captured, as a failed delivery has no (user) response to pull it from
    NSString* key = alert[KEY_KEY];

    //save as shown
    // needed so related (same process!) alerts aren't delivered as well
    // note: done *before* delivery, so a client disconnect/XPC error that lands right after delivery
    //       finds (and cleans up) this state ...otherwise the alert stays 'shown' forever, w/ no one to answer it
    [alerts addShown:alert];

    //track the primary (paused) flow alongside related flows
    // so it's resumed on reply (via processRelatedFlow), reaped if the process dies, or released on disconnect
    [self addRelatedFlow:key flow:flow];

    //deliver alert
    // and process user response
    if(YES != [alerts deliver:alert reply:^(NSDictionary* alert)
    {
        //re-strengthen to avoid races within the block
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong NEFilterSocketFlow* strongFlow = weakFlow;

        //no response?
        // (async) XPC error, e.g. client went away, or dropped the reply
        if(nil == alert)
        {
            //handle
            [strongSelf alertFailed:key];
            return;
        }

        //log msg
        // note, this msg persists in log
        os_log(logHandle, "(user) response: \"%@\" for %{public}@, that was trying to connect to %{public}@:%{public}@", (RULE_STATE_BLOCK == [alert[KEY_ACTION] unsignedIntValue]) ? @"block" : @"allow", alert[KEY_PATH], alert[KEY_ENDPOINT_ADDR], alert[KEY_ENDPOINT_PORT]);

        //'once'? no rule created
        // apply the user's verdict to just this (alerted) flow; the next flow will re-prompt
        if(RuleDurationOnce == [alert[KEY_DURATION] intValue])
        {
            //dbg msg
            os_log_debug(logHandle, "'once' response, so just handling here ...no rule will be created");
            
            //verdict from user's action
            NEFilterNewFlowVerdict* verdict = (RULE_STATE_BLOCK == [alert[KEY_ACTION] unsignedIntValue])
                ? [NEFilterNewFlowVerdict dropVerdict]
                : [NEFilterNewFlowVerdict allowVerdict];

            //resume this (alerted) flow, & pull it from the queue so it isn't re-processed below
            // note: may be gone, if its process exited (and so it was reaped) before the user responded
            if(nil != strongFlow)
            {
                [strongSelf resumeFlow:strongFlow withVerdict:verdict];
                [strongSelf removeRelatedFlow:strongFlow forKey:alert[KEY_KEY]];
            }
        }
        //otherwise create a rule (from user's response)
        else
        {
            //init rule
            rule = [[Rule alloc] init:alert];

            //add / save
            [rules add:rule save:![rule isTemporary]];

            //tell user rules changed
            [alerts.xpcUserClient rulesChanged];
        }

        //remove from 'shown'
        [alerts removeShown:alert[KEY_KEY]];

        //process remaining paused flows for this process
        // rule path: each re-evaluates against the new rule & is resumed
        // 'once' path: the next flow finds no rule -> generates its own alert
        [strongSelf processRelatedFlow:alert[KEY_KEY]];
    }])
    {
        //failed to deliver
        [self alertFailed:key];
    }

    return;
}

//alert wasn't delivered (or its response was lost)
// un-'show' it & allow all held flows for the process (the alerted flow is tracked as related, so it's included)
// note: safe to run alongside the XPC invalidation handler's cleanup, as 'resumeFlowsForKey:' drops the key under the lock
-(void)alertFailed:(NSString*)key
{
    //dbg msg
    os_log_debug(logHandle, "alert for %{public}@ wasn't delivered/answered, cleaning up", key);

    //remove from 'shown'
    [alerts removeShown:key];

    //allow (& release) all held flows
    [self resumeFlowsForKey:key verdict:[NEFilterNewFlowVerdict allowVerdict]];

    return;
}


//add an alert to 'related'
// invoked when there is already an alert shown for process
// once user responds to alert, these will then be processed
-(void)addRelatedFlow:(NSString*)key flow:(NEFilterSocketFlow*)flow
{
    //dbg msg
    os_log_debug(logHandle, "adding flow to 'related': %{public}@ / %{public}@", key, flow);
    
    if(!key) {
        return;
    }
    
    //sync/save
    @synchronized(self.relatedFlows)
    {
        //first time
        // init (ordered) set for item (process) flows
        if(!self.relatedFlows[key]) {
            self.relatedFlows[key] = [NSMutableOrderedSet orderedSet];
        }

        //add
        [self.relatedFlows[key] addObject:flow];
    }

    return;
}

//process any related flows
-(void)processRelatedFlow:(NSString*)key
{
    //dbg msg
    @synchronized(self.relatedFlows) {
        os_log_debug(logHandle, "processing %lu related flow(s) for %{public}@", (unsigned long)[self.relatedFlows[key] count], key);
    }

    while(YES)
    {
        NEFilterSocketFlow* flow = nil;

        //dequeue one flow
        @synchronized(self.relatedFlows) {
            
            NSMutableOrderedSet* queue = self.relatedFlows[key];
            
            //done?
            if(!queue.count) {
                os_log_debug(logHandle, "drained (processed) all related flows");
                [self.relatedFlows removeObjectForKey:key];
                break;
            }
            
            flow = queue.firstObject;
            [queue removeObjectAtIndex:0];
        }

        //process
        FlowVerdict flowVerdict = [self processEvent:flow];

        //(still) related?
        // (re)add and be done for now
        if(flowVerdict == kFlowVerdictRelated) {
            os_log_debug(logHandle, "flow is (still) related");
            [self addRelatedFlow:key flow:flow];
            break;
        }
        
        //paused (asked user)
        // asked user, so be done for now too
        else if(flowVerdict == kFlowVerdictPause) {
            os_log_debug(logHandle, "flow is paused");
            break;
        }
        
        //resume flow
        NEFilterNewFlowVerdict* verdict = (flowVerdict == kFlowVerdictBlock)
            ? [NEFilterNewFlowVerdict dropVerdict]
            : [NEFilterNewFlowVerdict allowVerdict];
        
    
        os_log_debug(logHandle, "resuming related flow with %{public}@", verdict);

        [self resumeFlow:flow withVerdict:verdict];
    }
    
    os_log_debug(logHandle, "done processing related flows");
}

//resume flows + drop their key(s)
// pass a (process) key to resume just that one; pass nil to resume all keys
-(void)resumeFlowsForKey:(NSString*)key verdict:(NEFilterNewFlowVerdict*)verdict
{
    //flows to resume
    NSMutableArray* flows = [NSMutableArray array];
    
    //sync
    // grab held flows & drop the key(s)
    @synchronized(self.relatedFlows)
    {
        //one key, or all keys (nil)
        NSArray* keys = (nil != key) ? @[key] : self.relatedFlows.allKeys;
        for(NSString* k in keys)
        {
            [flows addObjectsFromArray:[self.relatedFlows[k] array]];
            [self.relatedFlows removeObjectForKey:k];
        }
    }
    
    //resume
    // outside the lock, as the framework may sync w/ the provider queue
    for(NEFilterSocketFlow* flow in flows)
    {
        [self resumeFlow:flow withVerdict:verdict];
    }

    return;
}

//remove a single (specific) flow from a key's queue
// (e.g. an 'allow/block once' flow that was resumed directly)
-(void)removeRelatedFlow:(NEFilterSocketFlow*)flow forKey:(NSString*)key
{
    //sync
    @synchronized(self.relatedFlows)
    {
        //remove the flow
        [self.relatedFlows[key] removeObject:flow];

        //drop the key if now empty
        if(0 == [self.relatedFlows[key] count])
        {
            [self.relatedFlows removeObjectForKey:key];
        }
    }

    return;
}

//reap artifacts of terminated processes
// 1. paused flows held for a process that exited (would otherwise be held/leaked forever)
// 2. temporary ('while process runs') rules whose process exited, plus any expired rules
-(void)reapDeadFlows
{
    //flows to resume
    NSMutableArray* flows = [NSMutableArray array];
    
    //dbg msg
    os_log_debug(logHandle, "cleaning up flows from terminated processes...");

    //sync
    @synchronized(self.relatedFlows)
    {
        //note: iterating a snapshot (allKeys), so safe to mutate the dict in the loop
        for(NSString* key in self.relatedFlows.allKeys)
        {
            //check each flow
            // note: iterating a copy, so safe to remove from the queue in the loop
            for(NEFilterSocketFlow* flow in [self.relatedFlows[key] copy])
            {
                //pid via the flow's (kernel) audit token
                pid_t pid = audit_token_to_pid(*(audit_token_t*)flow.sourceAppAuditToken.bytes);

                //process still alive?
                // leave its flow be (still awaiting a verdict)
                if((0 != pid) &&
                   (YES == isAlive(pid)))
                {
                    continue;
                }

                //process is gone
                // grab its held flow
                os_log_debug(logHandle, "process %d (key: %{public}@) has exited; reaping its flow", pid, key);
                [flows addObject:flow];
                [self.relatedFlows[key] removeObject:flow];
            }

            //no flows left for key?
            // remove key, but leave any 'shown' alert as is: it's only ever cleared by the user's reply
            // (or the client going away), so a new instance of the process gets no (duplicate) alert
            if(0 == [self.relatedFlows[key] count])
            {
                [self.relatedFlows removeObjectForKey:key];
            }
        }

        //dbg msg
        os_log_debug(logHandle, "related flows remaining: %lu key(s)", (unsigned long)self.relatedFlows.count);
    }
    
    //resume (drop) held flows of exited processes
    // ...except any created on their behalf by a (still running) delegate: those are allowed (see 'isDelegated:')
    // note: outside the lock, as the framework may sync w/ the provider queue
    for(NEFilterSocketFlow* held in flows)
    {
        [self resumeFlow:held withVerdict:(YES == [self isDelegated:held]) ? [NEFilterNewFlowVerdict allowVerdict] : [NEFilterNewFlowVerdict dropVerdict]];
    }

    //also clean up rules whose process has exited (temp/process rules) or that have expired
    // note: cleanup persists to disk; notify the UI if anything was removed (temp rules show in the rules window)
    if(0 != [rules cleanup:NO])
    {
        //rules changed
        [alerts.xpcUserClient rulesChanged];
    }

    return;
}

//is this DNS (UDP, remote port 53) that the system resolver is doing on the app's behalf?
// the flow is attributed to the app, but the socket is mDNSResponder's and is shared by every process
// resolving that name ...so dropping it breaks resolution of that name for all of them (see #920)
// note: only the resolver gets this exemption; other delegates (nsurlsessiond, web content, etc.) do not
-(BOOL)isResolverDNS:(NEFilterFlow*)flow
{
    //delegate's token
    NSData* token = nil;

    //not UDP, or not remote port 53?
    if( (IPPROTO_UDP != ((NEFilterSocketFlow*)flow).socketProtocol) ||
        (YES != [((NWHostEndpoint*)((NEFilterSocketFlow*)flow).remoteEndpoint).port isEqualToString:@"53"]) )
    {
        //bail
        return NO;
    }

    //grab (delegate's) token
    // macOS 13+ only
    if(@available(macOS 13.0, *))
    {
        //grab
        token = flow.sourceProcessAuditToken;
    }

    //none, or same as the app's?
    // not delegated, so the socket is the app's own ...rules apply as normal
    if( (nil == token) ||
        (YES == [token isEqualToData:flow.sourceAppAuditToken]) )
    {
        //bail
        return NO;
    }

    //delegate must be the system resolver
    // note: its path is on the sealed system volume, so a path compare is sound
    return [@"/usr/sbin/mDNSResponder" isEqualToString:getProcessPath(audit_token_to_pid(*(audit_token_t*)token.bytes))];
}

//was the flow created on behalf of its (now exited) app, by a (still running) delegate? ...if so, it's allowed
// e.g. mDNSResponder resolving a name for an app: the flow is attributed to the app, but the socket is mDNSResponder's
// ...and is shared by everybody resolving that name, so dropping it would break it for all of them (see #920)
// note: 'sourceProcessAuditToken' (macOS 13+) is the process that created the socket; it only differs from the app's
//       token for delegated flows, and only entitled system daemons can delegate, so there's nothing for an app to forge
-(BOOL)isDelegated:(NEFilterFlow*)flow
{
    //delegate's token
    NSData* token = nil;

    //grab token
    // macOS 13+ only
    if(@available(macOS 13.0, *))
    {
        //grab
        token = flow.sourceProcessAuditToken;
    }

    //none, or same as the app's?
    // not a delegated flow
    if( (nil == token) ||
        (YES == [token isEqualToData:flow.sourceAppAuditToken]) )
    {
        //bail
        return NO;
    }

    //delegate exited too?
    // nothing (left) to protect
    if(YES != isAlive(audit_token_to_pid(*(audit_token_t*)token.bytes)))
    {
        //bail
        return NO;
    }

    //log msg
    os_log(logHandle, "process %d has exited, but flow was created on its behalf by (still running) process %d, so allowing: %{public}@", audit_token_to_pid(*(audit_token_t*)flow.sourceAppAuditToken.bytes), audit_token_to_pid(*(audit_token_t*)token.bytes), ((NEFilterSocketFlow*)flow).remoteEndpoint);

    return YES;
}

//loopback flow, from a process that has exited, that should be allowed?
// yes if 'allow localhost' is set (and not in block mode)
-(BOOL)isAllowedLocalhost:(NEFilterFlow*)flow
{
    return (YES == [preferences.preferences[PREF_ALLOW_LOCALHOST] boolValue]) &&
           (YES != [preferences.preferences[PREF_BLOCK_MODE] boolValue]) &&
           (YES == [self isLocalhostHostname:((NWHostEndpoint*)((NEFilterSocketFlow*)flow).remoteEndpoint).hostname]);
}

//flows from apps that use WebKit (Safari, any app w/ a WKWebView) are made by WebKit's (out-of-proc) networking helper
// so if process is that (Apple) helper, return the app it's working for: the flow's effective process (see #970)
// note: the effective pid isn't public (hence the KVC) ...and on any error, just stick w/ the helper
-(Process*)webKitClient:(Process*)helper flow:(NEFilterFlow*)flow
{
    //client's pid, token, and process
    pid_t pid = 0;
    NSData* token = nil;
    Process* client = nil;

    //not WebKit's (Apple-signed) helper?
    if( (Apple != [helper.csInfo[KEY_CS_SIGNER] intValue]) ||
        (YES != [helper.csInfo[KEY_CS_ID] isEqualToString:@"com.apple.WebKit.Networking"]) )
    {
        return helper;
    }

    //flow's effective pid
    if(YES == [flow respondsToSelector:NSSelectorFromString(@"epid")])
    {
        pid = [[flow valueForKey:@"epid"] intValue];
    }

    //create process obj for client
    if( (pid > 0) && (pid != helper.pid) &&
        (sizeof(audit_token_t) == (token = tokenForPid(pid)).length) )
    {
        client = [[Process alloc] init:(audit_token_t*)token.bytes];
    }
    if(nil == client) return helper;

    //dbg msg
    os_log_debug(logHandle, "process %d is WebKit's networking helper, so using its client: %d/%{public}@", helper.pid, client.pid, client.path);

    return client;
}

//create process object
-(Process*)createProcess:(NEFilterFlow*)flow
{
    //audit token
    audit_token_t* token = NULL;
    
    //process obj
    Process* process = nil;
    
    //extract (audit) token
    token = (audit_token_t*)flow.sourceAppAuditToken.bytes;
    
    //init process object, via audit token
    process = [[Process alloc] init:token];
    if(nil == process)
    {
        //err msg
        os_log_error(logHandle, "ERROR: failed to create process for %d", audit_token_to_pid(*token));
        
        //bail
        goto bail;
    }

    //WebKit's networking helper?
    // it makes the connections for Safari, and any app w/ a web view, so (try) use that app instead (see #970)
    process = [self webKitClient:process flow:flow];

    //sync to add to cache
    @synchronized(self.cache) {
        
        //add to cache
        [self.cache setObject:process forKey:flow.sourceAppAuditToken];
    }
    
bail:
    
    return process;
}

//get best hostname from flow
// prioritizes domain names over IP addresses
// uses same logic as active mode rule matching
-(NSString*)getBestHostnameFromFlow:(NEFilterSocketFlow*)flow
{
    //best hostname
    NSString* bestHostname = nil;
    
    //remote endpoint
    NWHostEndpoint* remoteEndpoint = nil;
    
    //extract remote endpoint
    remoteEndpoint = (NWHostEndpoint*)flow.remoteEndpoint;
    
    //priority 1: try flow.URL.host (best for domain names)
    if(flow.URL.host.length)
    {
        //dbg msg
        os_log_debug(logHandle, "using flow.URL.host as best hostname: %{public}@", flow.URL.host);
        
        //use it
        bestHostname = flow.URL.host;
        
        //done
        goto bail;
    }
    
    //priority 2: try flow.remoteHostname (macOS 11+)
    if(@available(macOS 11, *))
    {
        if(flow.remoteHostname.length)
        {
            //dbg msg
            os_log_debug(logHandle, "using flow.remoteHostname as best hostname: %{public}@", flow.remoteHostname);
            
            //use it
            bestHostname = flow.remoteHostname;
            
            //done
            goto bail;
        }
    }
    
    //priority 3: fallback to remoteEndpoint.hostname (may be IP address)
    if(remoteEndpoint.hostname.length)
    {
        //dbg msg
        os_log_debug(logHandle, "using remoteEndpoint.hostname as fallback hostname: %{public}@", remoteEndpoint.hostname);
        
        //use it
        bestHostname = remoteEndpoint.hostname;
    }
    
bail:
    
    //dbg msg
    os_log_debug(logHandle, "best hostname for flow: %{public}@", bestHostname);
    
    return bestHostname;
}

//check if hostname is a valid localhost address
// note: the unspecified addresses (0.0.0.0 / ::) are included, as the kernel treats them as 'this host'
-(BOOL)isLocalhostHostname:(NSString*)hostname {
    
    struct sockaddr_in sa4 = {0};
    struct sockaddr_in6 sa6 = {0};
    
    //sanity check
    if(!hostname.length) {
        return NO;
    }
    
    //exact matches for localhost or IPv6 loopback
    if([hostname isEqualToString:@"::1"] ||
       [hostname isEqualToString:@"localhost"]) {
        return YES;
    }
    
    //check for valid IPv4 loopback range (127.0.0.0/8), or unspecified (0.0.0.0)
    if(inet_pton(AF_INET, hostname.UTF8String, &(sa4.sin_addr)) == 1) {
        return ( (IN_LOOPBACK(ntohl(sa4.sin_addr.s_addr))) ||
                 (INADDR_ANY == ntohl(sa4.sin_addr.s_addr)) );
    }
    
    //check for valid IPv6 loopback (::1), or unspecified (::)
    if(inet_pton(AF_INET6, [hostname UTF8String], &(sa6.sin6_addr)) == 1) {
        return ( (IN6_IS_ADDR_LOOPBACK(&sa6.sin6_addr)) ||
                 (IN6_IS_ADDR_UNSPECIFIED(&sa6.sin6_addr)) );
    }
    
    //not a valid localhost address
    return NO;
}

@end

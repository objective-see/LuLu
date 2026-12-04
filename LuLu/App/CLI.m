//
//  file: CLI.m
//  project: LuLu (main app)
//  description: read-only cmdline queries: '-rules' and '-explain'
//
//  note: these never change anything, and never talk to the network extension (no XPC)
//

#import "CLI.h"
#import "Rule.h"
#import "consts.h"
#import "signing.h"
#import "utilities.h"

#import <arpa/inet.h>

//expose Rule's (existing) key generation
// so keys are generated exactly as the extension does
@interface Rule (CLI)
-(NSString*)generateKey;
@end

//path of the active rules file
// honors the current profile, like -[Rules getPath]
NSString* cliRulesPath(NSDictionary* defaultPreferences)
{
    //current profile
    // note: like -[Preferences getCurrentProfile], always read from the *default* prefs
    NSString* currentProfile = defaultPreferences[PREF_CURRENT_PROFILE];

    //profile? rules are in its directory
    if(0 != currentProfile.length)
    {
        return [currentProfile stringByAppendingPathComponent:RULES_FILE];
    }

    //default
    return [INSTALL_DIRECTORY stringByAppendingPathComponent:RULES_FILE];
}

//load (unarchive) rules from disk
// same allowed classes as -[Rules unarchiveRulesData:]
NSDictionary* cliLoadRules(NSString* path, NSError** error)
{
    //archived rules
    NSData* data = [NSData dataWithContentsOfFile:path options:0 error:error];
    if(nil == data) return nil;

    //unarchive
    id rules = [NSKeyedUnarchiver unarchivedObjectOfClasses:[NSSet setWithArray:@[[NSDictionary class], [NSArray class], [NSString class], [NSNumber class], [NSMutableSet class], [NSDate class], [Rule class]]] fromData:data error:error];

    //sanity check
    if(YES != [rules isKindOfClass:[NSDictionary class]]) return nil;

    return rules;
}

//rules to export, per item
// same filtering as 'Rules -> Export...': skip temporary rules, and (optionally) non user-created ones
static NSArray* exportableRules(NSArray* itemRules, BOOL userOnly)
{
    //rules
    NSMutableArray* exportable = [NSMutableArray array];

    for(Rule* rule in itemRules)
    {
        //skip temp
        if(YES == [rule isTemporary]) continue;

        //skip non user created
        if( (YES == userOnly) && (YES != [rule isUserCreated]) ) continue;

        //add
        [exportable addObject:rule];
    }

    return exportable;
}

//convert rules to JSON
// same format as 'Rules -> Export...', so output can be imported via 'Rules -> Import...'
NSString* cliRulesToJSON(NSDictionary* rules, BOOL userOnly)
{
    //JSON
    NSMutableString* json = [NSMutableString stringWithString:@"{"];

    //sorted, for stable (diff-able) output
    for(NSString* key in [rules.allKeys sortedArrayUsingSelector:@selector(compare:)])
    {
        //item's rules
        NSArray* itemRules = exportableRules(rules[key][KEY_RULES], userOnly);
        if(0 == itemRules.count) continue;

        //add key
        [json appendFormat:@"%@ : [", toEscapedJSON(key)];

        //add each rule
        for(Rule* rule in itemRules)
        {
            [json appendFormat:@"{%@},", [rule toJSON]];
        }

        //remove last ','
        [json deleteCharactersInRange:NSMakeRange(json.length-1, 1)];

        //end
        [json appendString:@"],"];
    }

    //remove last ','
    if(YES == [json hasSuffix:@","]) [json deleteCharactersInRange:NSMakeRange(json.length-1, 1)];

    //end
    [json appendString:@"}"];

    return json;
}

//generate an item's rule key from its path
// static code signing info + -[Rule generateKey], i.e. the same algorithm the extension uses
NSString* cliKeyForPath(NSString* path)
{
    //item
    Rule* item = [[Rule alloc] init];
    item.path = path;

    //signing info
    // the extension keys a flow by the running process's (dynamic) signing info, validated w/ default flags (Process.m)
    // ...so statically, the closest equivalent is to skip resources (and nested code / other architectures); only used if valid
    NSMutableDictionary* csInfo = extractSigningInfo(0, path, kSecCSDefaultFlags | kSecCSDoNotValidateResources);
    if( (nil != csInfo[KEY_CS_STATUS]) &&
        (noErr == [csInfo[KEY_CS_STATUS] intValue]) )
    {
        item.csInfo = csInfo;
    }

    return [item generateKey];
}

//address family of an endpoint name (AF_INET/AF_INET6), or 0 if not a numeric IP
static int familyOf(NSString* name)
{
    //buffer
    unsigned char buffer[sizeof(struct in6_addr)] = {0};

    if(1 == inet_pton(AF_INET, name.UTF8String, buffer)) return AF_INET;
    if(1 == inet_pton(AF_INET6, name.UTF8String, buffer)) return AF_INET6;

    return 0;
}

//check if rule's endpoint addr matches "any"
// mirrors -[Rules matchAnyEndpoint:flow:], with the flow's family derived from the endpoint names
static BOOL matchAnyEndpoint(Rule* rule, NSArray* endpointNames)
{
    //'*'
    if(YES == [rule.endpointAddr isEqualToString:VALUE_ANY]) return YES;

    //'0.0.0.0/0' or '::/0'
    for(NSString* name in endpointNames)
    {
        if( (AF_INET == familyOf(name)) && (YES == [rule.endpointAddr isEqualToString:@"0.0.0.0/0"]) ) return YES;
        if( (AF_INET6 == familyOf(name)) && (YES == [rule.endpointAddr isEqualToString:@"::/0"]) ) return YES;
    }

    return NO;
}

//check if rule's endpoint addr matches
// mirrors -[Rules endpointAddrMatch:rule:] (regex/glob, CIDR/range, else exact addr or host)
static BOOL endpointAddrMatch(Rule* rule, NSArray* endpointNames)
{
    //regex or glob
    if( (EndpointTypeRegex == rule.isEndpointAddrRegex) ||
        (EndpointTypeGlob == rule.isEndpointAddrRegex) )
    {
        NSRegularExpression* regex = [rule compiledEndpointRegex];
        if(nil == regex) return NO;

        for(NSString* name in endpointNames)
        {
            if(0 != [regex numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)]) return YES;
        }
        return NO;
    }

    //CIDR / IP range
    if(EndpointTypeCIDR == rule.isEndpointAddrRegex)
    {
        for(NSString* name in endpointNames)
        {
            if(YES == [rule endpointAddrInRange:name]) return YES;
        }
        return NO;
    }

    //exact (addr, or host)
    for(NSString* name in endpointNames)
    {
        if(NSOrderedSame == [rule.endpointAddr caseInsensitiveCompare:name]) return YES;
        if( (nil != rule.endpointHost) && (NSOrderedSame == [rule.endpointHost caseInsensitiveCompare:name]) ) return YES;
    }

    return NO;
}

//rule, as dictionary (w/ the export's field names)
// note: built from the properties, as -toJSON doesn't escape all fields
static NSDictionary* ruleInfo(Rule* rule)
{
    NSMutableDictionary* info = [NSMutableDictionary dictionary];

    info[@"uuid"] = rule.uuid;
    info[@"key"] = rule.key;
    info[@"path"] = rule.path;
    info[@"name"] = rule.name;
    info[@"endpointAddr"] = rule.endpointAddr;
    info[@"endpointHost"] = rule.endpointHost;
    info[@"endpointPort"] = rule.endpointPort;
    info[@"isEndpointAddrRegex"] = @(rule.isEndpointAddrRegex);
    info[@"type"] = rule.type;
    info[@"scope"] = rule.scope;
    info[@"action"] = rule.action;
    info[@"isDisabled"] = rule.isDisabled;
    info[@"expiration"] = (nil != rule.expiration) ? [[[NSISO8601DateFormatter alloc] init] stringFromDate:rule.expiration] : nil;

    return info;
}

//explain which saved rule would match an (app, endpoint, port)
// mirrors the precedence in -[Rules find:flow:]:
//  candidate sets are checked in order global -> directory -> item (later matches win within a tier)
//  then the best tier wins: exact (addr & port) > partial (addr or port) > any ('*:*')
NSDictionary* cliExplain(NSDictionary* rules, NSString* key, NSString* path, NSArray<NSString*>* endpointNames, NSString* port)
{
    //candidates
    NSMutableArray* considered = [NSMutableArray array];

    //matches, per tier
    Rule* exactMatch = nil;
    Rule* partialMatch = nil;
    Rule* anyMatch = nil;

    //notes
    NSMutableArray* notes = [NSMutableArray array];

    //candidate sets, in the order the extension checks them
    NSMutableArray* sets = [NSMutableArray array];

    //global rules
    if(nil != rules[VALUE_ANY][KEY_RULES]) [sets addObject:@[@"global", rules[VALUE_ANY][KEY_RULES]]];

    //directory rules
    // i.e. any rule that's '/<anything>/*'
    // note: like the extension, in (unspecified) dictionary order
    NSMutableArray* directoryRules = [NSMutableArray array];
    NSUInteger directories = 0;
    for(NSString* itemKey in rules)
    {
        Rule* first = [rules[itemKey][KEY_RULES] firstObject];
        if( (YES == first.isDirectory.boolValue) &&
            (YES == [path hasPrefix:[itemKey substringToIndex:itemKey.length-1]]) )
        {
            [directoryRules addObjectsFromArray:rules[itemKey][KEY_RULES]];
            directories++;
        }
    }
    if(0 != directoryRules.count) [sets addObject:@[@"directory", directoryRules]];

    //item rules
    if(nil != rules[key][KEY_RULES]) [sets addObject:@[@"item", rules[key][KEY_RULES]]];

    //check each set
    for(NSArray* set in sets)
    {
        for(Rule* rule in set[1])
        {
            //result for this rule
            NSString* result = @"no match";

            //flags
            BOOL portAny = [rule.endpointPort isEqualToString:VALUE_ANY];
            BOOL endpointAny = matchAnyEndpoint(rule, endpointNames);

            //disabled
            if(0 != rule.isDisabled.intValue) result = @"skipped (disabled)";

            //temporary
            // note: these aren't saved to disk, so shouldn't be seen
            else if(YES == [rule isTemporary]) result = @"skipped (temporary)";

            //expired
            else if( (nil != rule.expiration) && (NSOrderedDescending == [[NSDate date] compare:rule.expiration]) ) result = @"skipped (expired)";

            //any addr, any port
            else if( (YES == portAny) && (YES == endpointAny) ) { anyMatch = rule; result = @"any"; }

            //any port, check addr
            else if(YES == portAny) { if(YES == endpointAddrMatch(rule, endpointNames)) { partialMatch = rule; result = @"partial (addr)"; } }

            //any addr, check port
            else if(YES == endpointAny) { if(YES == [rule.endpointPort isEqualToString:port]) { partialMatch = rule; result = @"partial (port)"; } }

            //both set, check both
            else if( (YES == endpointAddrMatch(rule, endpointNames)) && (YES == [rule.endpointPort isEqualToString:port]) ) { exactMatch = rule; result = @"exact"; }

            //save
            [considered addObject:@{@"set": set[0], @"result": result, @"rule": ruleInfo(rule)}];
        }
    }

    //winner
    Rule* match = exactMatch ?: (partialMatch ?: anyMatch);

    //what's not modeled
    [notes addObject:@"saved rules only: block mode, block/allow lists, passive mode and the 'allow localhost/Apple/installed/DNS/simulator' preferences are checked by the extension outside of rule matching (as are flows while another user is logged in at the console)"];
    [notes addObject:@"'process + kids' rules inherited from a parent process need the live process tree, so are not evaluated"];
    
    //overlapping directory rules?
    // the extension checks them in dictionary order, which isn't defined
    if(directories > 1)
    {
        [notes addObject:@"rules for more than one directory apply; the extension checks these in an unspecified order, so if several match at the same level, the winner may differ"];
    }
    
    //path doesn't exist?
    if(YES != [[NSFileManager defaultManager] fileExistsAtPath:path])
    {
        [notes addObject:@"app path doesn't exist, so its key is the path itself (no code signing info)"];
    }

    //rules saved under the item's path (rather than its signing key)?
    // the extension only uses the path as key if the process's code signature can't be validated
    if( (nil == rules[key]) && (nil != rules[path]) )
    {
        [notes addObject:[NSString stringWithFormat:@"no rules under this item's signing key, but there are rules under its path ('%@'), which LuLu only uses if the running process's code signature can't be validated", path]];
    }

    //no IP given?
    if(0 == [endpointNames indexesOfObjectsPassingTest:^BOOL(NSString* name, NSUInteger idx, BOOL* stop) { return 0 != familyOf(name); }].count)
    {
        [notes addObject:@"no numeric IP given (-ip), so '0.0.0.0/0', '::/0' and CIDR/range rules were not evaluated against one"];
    }

    return @{
        @"key": key ?: @"",
        @"path": path ?: @"",
        @"endpoint": endpointNames,
        @"port": port ?: @"",
        @"match": (nil != match) ? ruleInfo(match) : [NSNull null],
        @"verdict": (nil == match) ? @"no saved rule matches (LuLu would alert, or apply passive mode / preferences)" :
                    ((RULE_STATE_ALLOW == match.action.intValue) ? @"allow" : @"block"),
        @"considered": considered,
        @"notes": notes
    };
}

//usage
static void usage(void)
{
    printf("\nLuLu read-only cmdline queries (nothing is changed):\n\n");
    printf("  -rules [-userOnly] [-file <rules.plist>]\n");
    printf("      saved rules as JSON, in the same format as 'Rules -> Export...'\n\n");
    printf("  -explain <app path> <host or IP> <port> [-ip <remote IP>] [-file <rules.plist>]\n");
    printf("      which saved rule would match a connection, and why\n\n");
}

//value of an option (e.g. '-file <path>')
static NSString* optionValue(NSArray* arguments, NSString* name)
{
    NSUInteger index = [arguments indexOfObject:name];
    if( (NSNotFound == index) || (index+1 >= arguments.count) ) return nil;
    
    return arguments[index+1];
}

//positional arguments, after the query
// i.e. not options (or their values)
static NSArray* positionals(NSArray* arguments)
{
    NSMutableArray* positionals = [NSMutableArray array];
    
    for(NSUInteger i = 2; i < arguments.count; i++)
    {
        //options w/ a value
        if( (YES == [arguments[i] isEqualToString:@"-file"]) ||
            (YES == [arguments[i] isEqualToString:@"-ip"]) ) { i++; continue; }
        
        //flags
        if(YES == [arguments[i] isEqualToString:@"-userOnly"]) continue;
        
        [positionals addObject:arguments[i]];
    }
    
    return positionals;
}

//is cmdline query?
// '-rules' or '-explain'
BOOL cliIsQuery(NSArray* arguments)
{
    return ( (arguments.count > 1) &&
             ((YES == [arguments[1] isEqualToString:@"-rules"]) || (YES == [arguments[1] isEqualToString:@"-explain"])) );
}

//run cmdline query
// returns exit status (0: ok, -1: error)
int cliQuery(NSArray* arguments)
{
    //rules
    NSDictionary* rules = nil;
    
    //error
    NSError* error = nil;
    
    //rules file
    // either specified, or the active one (honoring the current profile)
    NSString* rulesFile = optionValue(arguments, @"-file") ?: cliRulesPath([NSDictionary dictionaryWithContentsOfFile:[INSTALL_DIRECTORY stringByAppendingPathComponent:PREFS_FILE]]);
    
    //args
    NSArray* args = positionals(arguments);
    
    //'-explain' needs app, host, port
    // '-rules' takes none, and options need a value
    if( ((YES == [arguments[1] isEqualToString:@"-explain"]) && (3 != args.count)) ||
        ((YES == [arguments[1] isEqualToString:@"-rules"]) && (0 != args.count)) ||
        ((YES == [arguments containsObject:@"-file"]) && (nil == optionValue(arguments, @"-file"))) ||
        ((YES == [arguments containsObject:@"-ip"]) && (nil == optionValue(arguments, @"-ip"))) )
    {
        usage();
        return -1;
    }
    
    //load
    rules = cliLoadRules(rulesFile, &error);
    if(nil == rules)
    {
        printf("\nLULU ERROR: failed to load rules from %s (%s)\n\n", rulesFile.UTF8String, error.localizedDescription.UTF8String);
        return -1;
    }
    
    //'-rules'
    if(YES == [arguments[1] isEqualToString:@"-rules"])
    {
        printf("%s\n", cliRulesToJSON(rules, [arguments containsObject:@"-userOnly"]).UTF8String);
        return 0;
    }
    
    //'-explain'
    // note: like the extension's process path (SecCodeCopyPath), an app is its bundle, not its executable
    NSString* path = [NSURL fileURLWithPath:args[0]].URLByResolvingSymlinksInPath.path;
    
    //endpoint names
    // what LuLu sees for the flow: host name and/or remote IP
    NSMutableArray* names = [NSMutableArray arrayWithObject:args[1]];
    if(nil != optionValue(arguments, @"-ip")) [names addObject:optionValue(arguments, @"-ip")];
    
    //explain & print
    NSData* json = [NSJSONSerialization dataWithJSONObject:cliExplain(rules, cliKeyForPath(path), path, names, args[2]) options:NSJSONWritingPrettyPrinted|NSJSONWritingSortedKeys|NSJSONWritingWithoutEscapingSlashes error:NULL];
    printf("%s\n", [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String);
    
    return 0;
}

//
//  file: StatusBarMenu.m
//  project: lulu (login item)
//  description: menu handler for status bar icon
//
//  created by Patrick Wardle
//  copyright (c) 2017 Objective-See. All rights reserved.
//

#import "consts.h"
#import "utilities.h"
#import "Extension.h"
#import "AppDelegate.h"
#import "StatusBarItem.h"
#import "StatusBarPopoverController.h"
#import "TrafficFormatter.h"

@import ObjectiveS;

/* GLOBALS */

//log handle
extern os_log_t logHandle;

//xpc for daemon comms
extern XPCDaemonClient* xpcDaemonClient;

//menu items
enum menuItems
{
    status = 100,
    profile,
    toggle,
    rulesShow,
    rulesAdd,
    rulesExport,
    rulesImport,
    rulesCleanup,
    profilesManage,
    prefs,
    monitor,
    traffic,
    trafficGraph,
    quit,
    uninstall,
    support,
    end
};

@implementation StatusBarItem

@synthesize isDisabled;
@synthesize statusItem;
@synthesize rulesMenuController;
@synthesize trafficEnabled;
@synthesize trafficMonitor;
@synthesize trafficPopover;
@synthesize trafficMenuItem;
@synthesize trafficGraphMenuItem;

//init method
// set some intial flags, init daemon comms, etc.
-(id)init:(NSMenu*)menu preferences:(NSDictionary*)preferences
{
    //token
    static dispatch_once_t onceToken = 0;
    
    //super
    self = [super init];
    if(self != nil)
    {
        //init rules (sub)menu handler
        rulesMenuController = [[RulesMenuController alloc] init];
        
        //create item
        [self createStatusItem:menu];
        
        //set state based on (existing) preferences
        self.isDisabled = [preferences[PREF_IS_DISABLED] boolValue];
        
        //only once
        // show popover
        dispatch_once(&onceToken, ^{
            
            //parent
            NSDictionary* parent = nil;
            
            //get real parent
            parent = getRealParent(getpid());
            
            //dbg msg
            os_log_debug(logHandle, "(real) parent: %{public}@", parent);
            
            //only show popover if we're not autolaunched
            if(YES != [parent[@"CFBundleIdentifier"] isEqualToString:@"com.apple.loginwindow"])
            {
                //dbg msg
                os_log_debug(logHandle, "...user launched, so will show status bar popover");
                
                //show
                [self showPopover];
            }
            
        });
    
        //set initial menu state
        [self setState];
        
        //set initial network traffic state (app-local preference)
        [self updateTrafficDisplay:[[NSUserDefaults standardUserDefaults] boolForKey:PREF_SHOW_TRAFFIC]];
    }
    
    return self;
}

//create status item
-(void)createStatusItem:(NSMenu*)menu
{
    //init status item
    statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    
    //set menu / delegate
    self.statusItem.menu = menu;
    self.statusItem.menu.delegate = self;
    
    //add network traffic items
    // inserted before the separator preceding 'Quit'
    trafficMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Show Network Traffic", @"Show Network Traffic") action:nil keyEquivalent:@""];
    trafficMenuItem.tag = traffic;
    
    trafficGraphMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Show Traffic Graph...", @"Show Traffic Graph...") action:nil keyEquivalent:@""];
    trafficGraphMenuItem.tag = trafficGraph;
    trafficGraphMenuItem.enabled = NO;
    
    NSInteger insertIndex = [menu indexOfItemWithTag:quit];
    if(insertIndex > 0)
    {
        if(YES == [menu itemAtIndex:(insertIndex - 1)].isSeparatorItem)
        {
            insertIndex--;
        }
        
        [menu insertItem:trafficGraphMenuItem atIndex:insertIndex];
        [menu insertItem:trafficMenuItem atIndex:insertIndex];
    }
    else
    {
        [menu addItem:trafficMenuItem];
        [menu addItem:trafficGraphMenuItem];
    }
    
    //set handler for each menu item
    [self setMenuHandler:menu];
    
    //disable first two menu items
    // as they are purely informative
    [menu.itemArray[0] setEnabled:NO];
    [menu.itemArray[0] setAction:nil];
    [menu.itemArray[1] setEnabled:NO];
    [menu.itemArray[1] setAction:nil];
    
    //init profiles items/sub-menu
    [self setProfile];
    
    return;
}

//menu 'will open' delegate
// make sure popover is closed
-(void)menuWillOpen:(NSMenu *)menu
{
    //make sure to close popover first
    if(YES == self.popover.shown)
    {
        //close
        [self.popover performClose:nil];
    }
    
    //close traffic graph
    if(YES == self.trafficPopover.shown)
    {
        //close
        [self.trafficPopover close];
    }
    
    return;
}

//set handler for menu item(s)
-(void)setMenuHandler:(NSMenu*)menu
{
    //iterate over all menu items
    // add target, enable, and handler for each
    for(NSMenuItem* menuItem in menu.itemArray)
    {
        //handle sub-menu(s)
        if(nil != menuItem.submenu)
        {
            //recursively set actions for submenu items
            [self setMenuHandler:menuItem.submenu];
            
            continue;
        }
        
        //set target
        menuItem.target = self;
        
        //enable
        menuItem.enabled = YES;
        
        //set action, to handler
        menuItem.action = @selector(handler:);
    }
    return;
}

//remove status item
-(void)removeStatusItem
{
    //stop traffic monitor
    [self.trafficMonitor stop];
    self.trafficMonitor = nil;
    
    //close graph
    if(YES == self.trafficPopover.shown)
    {
        [self.trafficPopover close];
    }
    self.trafficPopover = nil;
    
    //remove item
    [[NSStatusBar systemStatusBar] removeStatusItem:self.statusItem];
    
    //unset
    self.statusItem = nil;
    
    return;
}

//show popver
-(void)showPopover
{
    //alloc popover
    self.popover = [[NSPopover alloc] init];
    
    //don't want highlight for popover
    self.statusItem.button.cell.highlighted = NO;
    
    //set target
    self.statusItem.button.target = self;
    
    //set view controller
    self.popover.contentViewController = [[StatusBarPopoverController alloc] initWithNibName:@"StatusBarPopover" bundle:nil];
    
    //set behavior
    // don't want it close before timeout (unless user clicks '^')
    self.popover.behavior = NSPopoverBehaviorApplicationDefined;
    
    //set delegate
    self.popover.delegate = self;
    
    //close on click of the status item
    // note: while the popover is up, AppKit swallows clicks on the item (the menu doesn't open, nor are
    //       they delivered to the app), so only a global monitor sees them ...removed when the popover closes
    self.clickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^(NSEvent* event) {
        
        //click on status item (w/ popover shown)?
        // close popover
        if( (YES == self.popover.shown) &&
            (YES == NSPointInRect(NSEvent.mouseLocation, self.statusItem.button.window.frame)) )
        {
            //close
            [self.popover performClose:nil];
        }
    }];
    
    //show popover
    // have to wait cuz...
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0.5 * NSEC_PER_SEC), dispatch_get_main_queue(),
    ^{
        //show
        [self.popover showRelativeToRect:self.statusItem.button.bounds ofView:self.statusItem.button preferredEdge:NSMinYEdge];
    });

    //wait a bit
    // then automatically hide popup if user has not closed it
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(),
    ^{
        //still visible?
        // close it then...
        if(YES == self.popover.shown)
        {
            //close
            [self.popover performClose:nil];
        }
            
        //remove action handler
        self.statusItem.button.action = nil;
        
        //remove click monitor
        // (normally already done, when the popover closed)
        [self removeClickMonitor];
        
        //reset highlight mode
        ((NSButtonCell*)self.statusItem.button.cell).highlightsBy = NSContentsCellMask | NSChangeBackgroundCellMask;
    });
    
    return;
}

//remove (global) click monitor
-(void)removeClickMonitor
{
    //remove
    if(nil != self.clickMonitor)
    {
        //remove
        [NSEvent removeMonitor:self.clickMonitor];
        self.clickMonitor = nil;
    }
    
    return;
}

//cleanup popover
-(void)popoverDidClose:(NSNotification *)notification
{
    //unset
    self.popover = nil;
    
    //remove click monitor
    [self removeClickMonitor];
    
    //reset highlight mode
    ((NSButtonCell*)self.statusItem.button.cell).highlightsBy = NSContentsCellMask | NSChangeBackgroundCellMask;
    
    return;
}

//menu handler
-(void)handler:(id)sender
{
    //dbg msg
    os_log_debug(logHandle, "handling button click: %{public}@ (%ld)", ((NSButton*)sender).title, ((NSButton*)sender).tag);
    
    //handle user selection
    switch(((NSMenuItem*)sender).tag)
    {
        //toggle
        case toggle:
        {
            //dbg msg
            os_log_debug(logHandle, "toggling (%d -> %d)", self.isDisabled, !self.isDisabled);
        
            //invert since toggling
            self.isDisabled = !self.isDisabled;
        
            //set menu state
            [self setState];
        
            //update prefs
            [xpcDaemonClient updatePreferences:@{PREF_IS_DISABLED:[NSNumber numberWithBool:self.isDisabled]}];
            
            //toggle network extension based on (new) state
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
            ^{
                //toggle
                [[[Extension alloc] init] toggleNetworkExtension:!self.isDisabled];
            });
            
            break;
        }
           
        //rules: show
        case rulesShow:
            
            //show
            [self.rulesMenuController showRules];
            
            break;
            
        //rules: add
        case rulesAdd:
            
            //show first
            [self.rulesMenuController showRules];
            
            //add
            [self.rulesMenuController addRule];
            
            break;
            
        //rules: export
        case rulesExport:
            
            //show first
            [self.rulesMenuController showRules];
            
            //export
            [self.rulesMenuController exportRules];
            
            break;
        
        //rules: import
        case rulesImport:
            
            //import
            // note: importRules shows its own success/error alerts, and is silent on user cancel
            if(YES != [self.rulesMenuController importRules])
            {
                //cancel or error — don't pop the rules window
                goto bail;
            }
            
            //then show rules
            [self.rulesMenuController showRules];
            
            break;
            
        //rules: cleanup
        case rulesCleanup:
            
            //cleanup
            if([self.rulesMenuController cleanupRules] < 0)
            {
                //show alert
                showAlert(NSAlertStyleWarning, NSLocalizedString(@"ERROR: Failed to cleanup rules", @"ERROR: Failed to cleanup rules"), NSLocalizedString(@"See log for (more) details",@"See log for (more) details"), @[NSLocalizedString(@"OK",@"OK")]);
                
                //bail
                goto bail;
            }
            break;
        
        //profiles
        case profilesManage:
            [((AppDelegate*)[[NSApplication sharedApplication] delegate]) showPreferences:TOOLBAR_PROFILES_ID];
            break;
            
        //prefs
        // default to rules
        case prefs:
            [((AppDelegate*)[[NSApplication sharedApplication] delegate]) showPreferences:TOOLBAR_RULES_ID];
            break;
            
        //monitor
        // launch netiquette (with lulu args)
        case monitor:
        {
            //path
            NSURL* path = nil;
           
            //error
            NSError* error = nil;
           
            //init path
            path = [NSURL fileURLWithPath:[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:NETWORK_MONITOR]];
            
            //dbg msg
            os_log_debug(logHandle, "launching network monitor (%{public}@)", path);
            
            //launch
            // with args
            if(nil == [NSWorkspace.sharedWorkspace launchApplicationAtURL:path options:0 configuration:[NSDictionary dictionaryWithObject:@[@"-lulu"] forKey:NSWorkspaceLaunchConfigurationArguments] error:&error])
            {
                //err msg
                os_log_error(logHandle, "ERROR: failed to launch network monitor, %{public}@, (error: %{public}@)", path, error);
            }
            
            break;
        }
            
        //toggle network traffic display
        case traffic:
        {
            BOOL enabled = !self.trafficEnabled;
            [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:PREF_SHOW_TRAFFIC];
            [self updateTrafficDisplay:enabled];
            
            break;
        }
            
        //show traffic graph
        case trafficGraph:
            [self showTrafficGraph];
            
            break;
            
        //quit
        case quit:
            [((AppDelegate*)[[NSApplication sharedApplication] delegate]) quit:sender];
            break;
            
        //uninstall
        case uninstall:
            [((AppDelegate*)[[NSApplication sharedApplication] delegate]) uninstall:sender];
            break;
            
        //support
        case support:
            
            //open URL
            // invokes user's default browser
            [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:PATREON_URL]];
            break;
        
        default:
            
            break;
    }
    
bail:
    
    return;
}

//set current profile
-(void)setProfile
{
    //current
    NSString* current = [xpcDaemonClient getCurrentProfile];
    
    //profiles
    NSMutableArray* profiles = [xpcDaemonClient getProfiles];
    
    //grab menu
    NSMenu* menu = [((AppDelegate*)[[NSApplication sharedApplication] delegate]) profilesMenu];
    
    //set current profile
    if(nil != current)
    {
        //set
        [self.statusItem.menu itemWithTag:profile].title = [NSString stringWithFormat:NSLocalizedString(@"Profile: %@", @"Profile: %@"), current];
    }
    //otherwise (re)set to default
    else
    {
        //set
        [self.statusItem.menu itemWithTag:profile].title = NSLocalizedString(@"Profile: Default", @"Profile: Default");
    }
    
    //reset profiles menu
    [menu removeAllItems];
    
    //have profiles?
    // add each name and enable 'Switch' menu item
    if(0 != profiles.count)
    {
        //enable
        [[((AppDelegate*)[[NSApplication sharedApplication] delegate]) profileSwitchMenuItem] setEnabled:YES];
        
        //add default first/top
        [profiles insertObject:NSLocalizedString(@"Default", @"Default") atIndex:0];
        
        //add each name
        for(NSString *name in profiles)
        {
            //menu item
            NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:name action:@selector(switchToProfile:) keyEquivalent:@""];
            
            //target
            item.target = self;
            
            //default to off
            item.state = NSControlStateValueOff;
            
            //name
            // though keep default 'nil'
            if(NSOrderedSame != [name caseInsensitiveCompare:NSLocalizedString(@"Default", @"Default")])
            {
                //set
                item.representedObject = name;
            }
            
            //add
            [menu addItem:item];
            
            //should select 'default' as current?
            if( (nil == current) &&
                (NSOrderedSame == [name caseInsensitiveCompare:NSLocalizedString(@"Default", @"Default")]) )
            {
                //set
                item.state = NSControlStateValueOn;
            }
            
            //should select other as current?
            else if(YES == [item.title isEqualToString:current])
            {
                //set
                item.state = NSControlStateValueOn;
            }
        }
    }
    //otherwise disable
    else
    {
        //disable
        [[((AppDelegate*)[[NSApplication sharedApplication] delegate]) profileSwitchMenuItem] setEnabled:NO];
    }
    
    return;
}

//switch profile
- (void)switchToProfile:(NSMenuItem *)sender {
    
    //grab profile
    NSString* profile = sender.representedObject;
    
    //dbg msg
    os_log_debug(logHandle, "user wants to change profile to '%{public}@'", profile ? profile : @"Default");
    
    //set profile via XPC
    // nil is ok, means (re)set to default
    [xpcDaemonClient setProfile:profile];
    
    //tell app profiles changed
    // will also update status menu
    [((AppDelegate*)[[NSApplication sharedApplication] delegate]) profilesChanged];
    
    //tell app preferences changed
    [((AppDelegate*)[[NSApplication sharedApplication] delegate]) preferencesChanged:[xpcDaemonClient getPreferences]];
    
    //show alert
    showAlert(NSAlertStyleInformational, NSLocalizedString(@"Profile Switched", @"Profile Switched"), [NSString stringWithFormat:NSLocalizedString(@"Current profile is now: '%@'.", @"Current profile is now: '%@'."), nil != profile ? profile : NSLocalizedString(@"Default", @"Default")], @[NSLocalizedString(@"OK", @"OK")]);
    
    return;
}


//enable/disable network traffic display
// uses Objective-S's Swift concurrency bridge for sampling and (optionally) Swift Charts
-(void)updateTrafficDisplay:(BOOL)enabled
{
    //update menu state
    self.trafficMenuItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.trafficGraphMenuItem.enabled = enabled;
    
    //no change?
    if( (enabled == self.trafficEnabled) &&
        ((YES == enabled) ? (nil != self.trafficMonitor) : (nil == self.trafficMonitor)) )
    {
        return;
    }
    
    //set
    self.trafficEnabled = enabled;
    
    //enabled?
    if(YES == enabled)
    {
        //variable width status item w/ compact text
        [self.statusItem setLength:NSVariableStatusItemLength];
        self.statusItem.button.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
        self.statusItem.button.imagePosition = NSImageLeading;
        self.statusItem.button.title = [TrafficFormatter statusTitleForUpload:0 download:0];
        
        //monitor
        if(nil == self.trafficMonitor)
        {
            self.trafficMonitor = [[TrafficMonitor alloc] init];
        }
        
        __weak typeof(self) weakSelf = self;
        [self.trafficMonitor startWithHandler:^(TrafficSample* sample) {
            weakSelf.statusItem.button.title = [TrafficFormatter statusTitleForUpload:sample.uploadBytesPerSecond download:sample.downloadBytesPerSecond];
        }];
    }
    else
    {
        //stop
        [self.trafficMonitor stop];
        self.trafficMonitor = nil;
        
        //close graph
        if(YES == self.trafficPopover.shown)
        {
            [self.trafficPopover close];
        }
        self.trafficPopover = nil;
        
        //restore square icon
        self.statusItem.button.title = @"";
        self.statusItem.button.imagePosition = NSImageOnly;
        [self.statusItem setLength:NSSquareStatusItemLength];
    }
    
    return;
}

//show traffic graph
// SwiftUI + Swift Charts stacked area chart hosted through Objective-S (OSHost / OSChart)
-(void)showTrafficGraph
{
    //samples
    NSArray<TrafficSample*>* samples = self.trafficMonitor.samples;
    TrafficSample* latest = samples.lastObject;
    
    //series values (KB/s, one sample per second, chronological)
    NSMutableArray<NSNumber*>* uploadValues = [NSMutableArray arrayWithCapacity:samples.count];
    NSMutableArray<NSNumber*>* downloadValues = [NSMutableArray arrayWithCapacity:samples.count];
    for(TrafficSample* sample in samples)
    {
        [uploadValues addObject:@(((double)sample.uploadBytesPerSecond) / 1024.0)];
        [downloadValues addObject:@(((double)sample.downloadBytesPerSecond) / 1024.0)];
    }
    
    //no samples (yet)?
    if(0 == samples.count)
    {
        [uploadValues addObject:@0.0];
        [downloadValues addObject:@0.0];
    }
    
    //colors
    OSColor* uploadColor = [OSColor colorWithRed:1.0 green:0.62 blue:0.04 alpha:1.0];
    OSColor* downloadColor = [OSColor blue];
    
    //series (download on the bottom, upload stacked on top)
    OSChartSeries* downloadSeries = [OSChartSeries seriesWithName:NSLocalizedString(@"Download", @"Download") values:downloadValues color:downloadColor];
    OSChartSeries* uploadSeries = [OSChartSeries seriesWithName:NSLocalizedString(@"Upload", @"Upload") values:uploadValues color:uploadColor];
    
    //title
    OSView* title = [[OSText text:NSLocalizedString(@"Network Traffic", @"Network Traffic")] fontWithSize:16.0];
    
    //subtitle
    OSView* subtitle = [[OSText text:NSLocalizedString(@"Last 60 seconds · stacked throughput", @"Last 60 seconds · stacked throughput")] foregroundColor:[OSColor secondaryLabel]];
    
    //latest values + legend (color-coded; right edge of chart matches these)
    NSString* uploadText = [NSString stringWithFormat:NSLocalizedString(@"● Upload ↑ %@", @"● Upload ↑ %@"), [TrafficFormatter formatBytesPerSecond:(nil != latest) ? latest.uploadBytesPerSecond : 0]];
    NSString* downloadText = [NSString stringWithFormat:NSLocalizedString(@"● Download ↓ %@", @"● Download ↓ %@"), [TrafficFormatter formatBytesPerSecond:(nil != latest) ? latest.downloadBytesPerSecond : 0]];
    OSView* uploadLegend = [[OSText text:uploadText] foregroundColor:uploadColor];
    OSView* downloadLegend = [[OSText text:downloadText] foregroundColor:downloadColor];
    OSStack* legend = [OSStack horizontal:@[downloadLegend, uploadLegend] spacing:16.0];
    
    //chart (macOS 13+)
    OSView* chart = nil;
    if(@available(macOS 13.0, *))
    {
        chart = [OSChart stackedAreaChart:@[downloadSeries, uploadSeries] valueLabel:@"KB/s"];
    }
    else
    {
        chart = [OSText text:NSLocalizedString(@"Traffic graph requires macOS 13 or newer.", @"Traffic graph requires macOS 13 or newer.")];
    }
    
    //root
    OSStack* stack = [OSStack vertical:@[title, subtitle, legend, chart] spacing:10.0];
    OSView* root = [[stack padding:16.0] frameWithWidth:380.0 height:340.0];
    
    //host
    OSHost* host = [[OSHost alloc] initWithRootView:root];
    
    //popover
    if(YES == self.trafficPopover.shown)
    {
        [self.trafficPopover close];
    }
    self.trafficPopover = [[NSPopover alloc] init];
    self.trafficPopover.contentViewController = host;
    self.trafficPopover.behavior = NSPopoverBehaviorTransient;
    [self.trafficPopover showRelativeToRect:self.statusItem.button.bounds ofView:self.statusItem.button preferredEdge:NSMinYEdge];
    
    return;
}

//set menu status
// logic based on 'isEnabled' iVar
-(void)setState
{
    //dbg msg
    os_log_debug(logHandle, "setting state to: %@", (self.isDisabled) ? @"disabled" : @"enabled");
    
    //set to disabled
    if(YES == self.isDisabled)
    {
        //update status
        [self.statusItem.menu itemWithTag:status].title = NSLocalizedString(@"LuLu: disabled", @"LuLu: disabled");
        
        //set icon
        self.statusItem.button.image = [NSImage imageNamed:@"StatusInactive"];
        
        //change toggle text
        [self.statusItem.menu itemWithTag:toggle].title = NSLocalizedString(@"Enable", @"Enable");
    }
    
    //set to enabled
    else
    {
        //update status
        [self.statusItem.menu itemWithTag:status].title = NSLocalizedString(@"LuLu: enabled", @"LuLu: enabled");
        
        //set icon
        self.statusItem.button.image = [NSImage imageNamed:@"StatusActive"];
        
        //change toggle text
        [self.statusItem.menu itemWithTag:toggle].title = NSLocalizedString(@"Disable", @"Disable");
    }
    
    return;
}

@end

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
    quit,
    uninstall,
    support,
    end
};

@implementation StatusBarItem

@synthesize isDisabled;
@synthesize statusItem;
@synthesize statusMenu;
@synthesize mainAppMenu;
@synthesize mainProfilesMenu;
@synthesize mainProfileSwitchMenuItem;
@synthesize rulesMenuController;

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
        //save menu
        self.statusMenu = menu;

        //init rules (sub)menu handler
        rulesMenuController = [[RulesMenuController alloc] init];
        
        //set handler for each menu item
        [self setMenuHandler:self.statusMenu];

        //disable first two menu items
        // as they are purely informative
        [self.statusMenu itemWithTag:status].enabled = NO;
        [self.statusMenu itemWithTag:status].action = nil;
        [self.statusMenu itemWithTag:profile].enabled = NO;
        [self.statusMenu itemWithTag:profile].action = nil;
        
        //set state based on (existing) preferences
        self.isDisabled = [preferences[PREF_IS_DISABLED] boolValue];
        
        //mirror status menu actions into the top-left application main menu
        // ensures actions (e.g. Rules -> Import/Export/Cleanup) remain accessible when status bar icon is hidden
        [self populateMainMenu];

        //show status bar icon unless running in 'no icon' mode
        if(YES != [preferences[PREF_NO_ICON_MODE] boolValue])
        {
            //create item
            [self createStatusItem];
            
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
        }

        //init profiles items/sub-menu
        [self setProfile];

        //set initial menu state
        [self setState];
    }
    
    return self;
}

//create status item
-(void)createStatusItem
{
    //already created?
    if(nil != self.statusItem)
    {
        return;
    }

    //init status item
    statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    
    //set menu / delegate
    self.statusItem.menu = self.statusMenu;
    self.statusItem.menu.delegate = self;
    
    //sync icon with current state
    [self setState];

    return;
}

//mirror status menu items into the top-left main menu bar
// reuses localized titles/submenus already loaded from MainMenu.xib
-(void)populateMainMenu
{
    //main menu
    NSMenu* mainMenu = NSApp.mainMenu;

    //app (LuLu) submenu
    NSMenu* appMenu = mainMenu.itemArray.firstObject.submenu;

    //insertion index (right before 'Quit LuLu')
    NSInteger insertIndex = 0;

    //items to insert into app menu
    NSArray* appItems = nil;

    //rules / profiles items
    NSMenuItem* rulesItem = nil;
    NSMenuItem* profilesItem = nil;

    //sanity check & idempotency
    if( (nil == mainMenu) ||
        (nil == appMenu) ||
        (nil == self.statusMenu) ||
        (nil != self.mainAppMenu) )
    {
        goto bail;
    }

    //save app menu ref
    self.mainAppMenu = appMenu;
    
    //insert right before 'Quit LuLu' (last item)
    insertIndex = MAX((NSInteger)0, (NSInteger)appMenu.numberOfItems - 1);

    //copy app-level items from status menu (0 = separator)
    appItems = @[@(status), @(toggle), @(0), @(prefs), @(monitor), @(0), @(uninstall), @(support), @(0)];

    //insert into LuLu app menu
    for(NSNumber* tag in appItems)
    {
        NSMenuItem* item = (0 == tag.integerValue) ? [NSMenuItem separatorItem] : [[self.statusMenu itemWithTag:tag.integerValue] copy];
        if(nil != item)
        {
            [appMenu insertItem:item atIndex:insertIndex++];
        }
    }

    //find Rules submenu item in status menu (by child tag, localization-independent)
    for(NSMenuItem* item in self.statusMenu.itemArray)
    {
        if(nil != [item.submenu itemWithTag:rulesShow])
        {
            rulesItem = item;
            break;
        }
    }

    //add top-level Rules menu
    if(nil != rulesItem)
    {
        NSMenuItem* mainRulesItem = [rulesItem copy];
        [mainMenu addItem:mainRulesItem];
    }

    //find Profiles submenu item in status menu
    profilesItem = [((AppDelegate*)[[NSApplication sharedApplication] delegate]) profilesMenuItem];
    if(nil == profilesItem)
    {
        for(NSMenuItem* item in self.statusMenu.itemArray)
        {
            if(nil != [item.submenu itemWithTag:profilesManage])
            {
                profilesItem = item;
                break;
            }
        }
    }

    //add top-level Profiles menu (with current profile indicator at top)
    if(nil != profilesItem)
    {
        NSMenuItem* mainProfilesItem = [profilesItem copy];
        NSMenu* profilesSubmenu = mainProfilesItem.submenu;

        //keep manual enable/disable control (e.g. for 'Switch' when no custom profiles exist)
        profilesSubmenu.autoenablesItems = NO;

        //locate copied 'Switch' submenu item
        for(NSMenuItem* subItem in profilesSubmenu.itemArray)
        {
            if(nil != subItem.submenu)
            {
                self.mainProfileSwitchMenuItem = subItem;
                break;
            }
        }

        //prepend current profile status display + separator
        NSMenuItem* profileStatusCopy = [[self.statusMenu itemWithTag:profile] copy];
        if(nil != profileStatusCopy)
        {
            [profilesSubmenu insertItem:[NSMenuItem separatorItem] atIndex:0];
            [profilesSubmenu insertItem:profileStatusCopy atIndex:0];
        }

        //save ref
        self.mainProfilesMenu = profilesSubmenu;

        //add to main menu
        [mainMenu addItem:mainProfilesItem];
    }
    
bail:
    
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
    //close popover if shown
    if(YES == self.popover.shown)
    {
        [self.popover performClose:nil];
    }
    
    //remove click monitor if active
    [self removeClickMonitor];

    //remove item
    if(nil != self.statusItem)
    {
        [[NSStatusBar systemStatusBar] removeStatusItem:self.statusItem];

        //unset
        self.statusItem = nil;
    }
    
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

//populate a 'Switch' profiles submenu and toggle its parent item
-(void)populateProfilesMenu:(NSMenu*)menu switchItem:(NSMenuItem*)switchItem profiles:(NSArray*)profiles current:(NSString*)current
{
    //sanity check
    if(nil == menu)
    {
        return;
    }
    
    //reset profiles menu
    [menu removeAllItems];
    
    //have profiles?
    // add each name and enable 'Switch' menu item
    if(0 != profiles.count)
    {
        //enable
        [switchItem setEnabled:YES];
        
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
        [switchItem setEnabled:NO];
    }

    return;
}

//set current profile
-(void)setProfile
{
    //app delegate
    AppDelegate* appDelegate = (AppDelegate*)[[NSApplication sharedApplication] delegate];

    //current
    NSString* current = [xpcDaemonClient getCurrentProfile];

    //profiles
    NSMutableArray* profiles = [xpcDaemonClient getProfiles];

    //profile label
    NSString* profileTitle = nil;

    //set current profile
    if(nil != current)
    {
        //set
        profileTitle = [NSString stringWithFormat:NSLocalizedString(@"Profile: %@", @"Profile: %@"), current];
    }
    //otherwise (re)set to default
    else
    {
        //set
        profileTitle = NSLocalizedString(@"Profile: Default", @"Profile: Default");
    }

    //update status menu & main menu
    [self.statusMenu itemWithTag:profile].title = profileTitle;
    [self.mainProfilesMenu itemWithTag:profile].title = profileTitle;

    //prepend 'Default' when custom profiles exist
    if(0 != profiles.count)
    {
        [profiles insertObject:NSLocalizedString(@"Default", @"Default") atIndex:0];
    }
    
    //populate status bar & main menu 'Switch' submenus
    [self populateProfilesMenu:appDelegate.profilesMenu switchItem:appDelegate.profileSwitchMenuItem profiles:profiles current:current];
    [self populateProfilesMenu:self.mainProfileSwitchMenuItem.submenu switchItem:self.mainProfileSwitchMenuItem profiles:profiles current:current];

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


//set menu status
// logic based on 'isEnabled' iVar
-(void)setState
{
    //titles & icon
    NSString* statusTitle = nil;
    NSString* toggleTitle = nil;
    NSString* iconName = nil;

    //dbg msg
    os_log_debug(logHandle, "setting state to: %@", (self.isDisabled) ? @"disabled" : @"enabled");
    
    //set to disabled
    if(YES == self.isDisabled)
    {
        statusTitle = NSLocalizedString(@"LuLu: disabled", @"LuLu: disabled");
        toggleTitle = NSLocalizedString(@"Enable", @"Enable");
        iconName = @"StatusInactive";
    }
    //set to enabled
    else
    {
        statusTitle = NSLocalizedString(@"LuLu: enabled", @"LuLu: enabled");
        toggleTitle = NSLocalizedString(@"Disable", @"Disable");
        iconName = @"StatusActive";
    }
    
    //update status menu & main menu
    [self.statusMenu itemWithTag:status].title = statusTitle;
    [self.statusMenu itemWithTag:toggle].title = toggleTitle;
    [self.mainAppMenu itemWithTag:status].title = statusTitle;
    [self.mainAppMenu itemWithTag:toggle].title = toggleTitle;

    //set icon (if status bar item is shown)
    self.statusItem.button.image = [NSImage imageNamed:iconName];

    return;
}

@end

//
//  AppDelegate.m
//  LuLu
//
//  Created by Patrick Wardle on 8/1/20.
//  Copyright (c) 2020 Objective-See. All rights reserved.
//

#import "consts.h"
#import "utilities.h"

#import "Update.h"
#import "Configure.h"
#import "Extension.h"
#import "AppDelegate.h"

#import <bsm/libbsm.h>
#import <Security/Security.h>

/* GLOBALS */

//log handle
extern os_log_t logHandle;

//alert windows
NSMutableDictionary* alerts = nil;

//xpc for daemon comms
XPCDaemonClient* xpcDaemonClient = nil;

@interface AppDelegate ()

@property (weak) IBOutlet NSWindow *window;

@end

//who may ask LuLu to quit, when self-defense is active
// loginwindow: logout/restart/shutdown, Dock & Activity Monitor: the user ...and LuLu itself
#define QUIT_REQUIREMENT @"(anchor apple and (identifier \"com.apple.loginwindow\" or identifier \"com.apple.dock\" or identifier \"com.apple.ActivityMonitor\")) or (anchor apple generic and certificate leaf[subject.OU] = \"VBG97UB4TA\")"

//is the sender of a (quit) apple event allowed?
// identified by its audit token, which is set by the system (so, can't be spoofed)
static BOOL isAllowedQuitSender(NSAppleEventDescriptor* event, NSString** sender)
{
    //allowed
    BOOL allowed = NO;

    //sender's audit token
    NSData* token = [event attributeDescriptorForKeyword:keySenderAuditTokenAttr].data;

    //code refs
    SecCodeRef code = NULL;
    SecStaticCodeRef staticCode = NULL;
    SecRequirementRef requirement = NULL;

    //signing info
    CFDictionaryRef info = NULL;

    //init
    *sender = @"unknown";

    //sanity check
    if(sizeof(audit_token_t) != token.length) goto bail;

    //sender's code
    if(errSecSuccess != SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)@{(__bridge NSString*)kSecGuestAttributeAudit:token}, kSecCSDefaultFlags, &code)) goto bail;

    //sender's identifier (for logging)
    if( (errSecSuccess == SecCodeCopyStaticCode(code, kSecCSDefaultFlags, &staticCode)) &&
        (errSecSuccess == SecCodeCopySigningInformation(staticCode, kSecCSDefaultFlags, &info)) &&
        (nil != ((__bridge NSDictionary*)info)[(__bridge NSString*)kSecCodeInfoIdentifier]) )
    {
        *sender = ((__bridge NSDictionary*)info)[(__bridge NSString*)kSecCodeInfoIdentifier];
    }

    //meets requirement?
    if(errSecSuccess != SecRequirementCreateWithString((__bridge CFStringRef)QUIT_REQUIREMENT, kSecCSDefaultFlags, &requirement)) goto bail;
    allowed = (errSecSuccess == SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement));

bail:

    if(NULL != info) CFRelease(info);
    if(NULL != requirement) CFRelease(requirement);
    if(NULL != staticCode) CFRelease(staticCode);
    if(NULL != code) CFRelease(code);

    return allowed;
}

@implementation AppDelegate

//asked to quit
// when self-defense is active, refuse if another (non-allowed) program is asking
// note: the user quitting via LuLu's own menu isn't an apple event, so is always allowed
-(NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)application
{
    //sender
    NSString* sender = nil;

    //(any) apple event that triggered this
    NSAppleEventDescriptor* event = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;

    //not a quit request (from another program)?
    if( (nil == event) ||
        (kAEQuitApplication != event.eventID) )
    {
        return NSTerminateNow;
    }

    //self-defense not active?
    if(SelfDefenseActive != [xpcDaemonClient selfDefenseStatus])
    {
        return NSTerminateNow;
    }

    //sender allowed?
    if(YES == isAllowedQuitSender(event, &sender))
    {
        //log msg
        os_log(logHandle, "self-defense: allowed quit request from %{public}@", sender);

        return NSTerminateNow;
    }

    //log msg
    os_log(logHandle, "self-defense: denied quit request from %{public}@", sender);

    return NSTerminateCancel;
}

@synthesize aboutWindowController;
@synthesize prefsWindowController;
@synthesize rulesWindowController;
@synthesize updateWindowController;
@synthesize startupWindowController;
@synthesize statusBarItemController;
@synthesize welcomeWindowController;

//main app interface
-(void)applicationDidFinishLaunching:(NSNotification *)aNotification
{
    //delay
    NSInteger delay = 1;
    
    //current version
    NSOperatingSystemVersion version = {0};
    
    //alert response
    NSModalResponse response = 0;
    
    //dbg msg
    os_log_debug(logHandle, "%s", __PRETTY_FUNCTION__);

    //don't relaunch
    [NSApp disableRelaunchOnLogin];
    
    //v1.0 version installed?
    // prompt / provide link to uninstall instructions / exit
    if(YES == [NSFileManager.defaultManager fileExistsAtPath:[INSTALL_DIRECTORY stringByAppendingPathComponent:@"LuLu.bundle"]])
    {
        //show alert
        response = showAlert(NSAlertStyleWarning, NSLocalizedString(@"Old Version of LuLu Installed", @"Old Version of LuLu Installed"), NSLocalizedString(@"This must be uninstalled before continuing. Click 'More Info' to learn how to uninstall it", @"This must be uninstalled before continuing\r\n.Click 'More Info' to learn how to uninstall it."), @[NSLocalizedString(@"More Info", @"More Info"), NSLocalizedString(@"Cancel", @"Cancel")]);
        
        //open link to uninstall instructions
        if(NSAlertSecondButtonReturn == response)
        {
            //open
            [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@#uninstall_v1", PRODUCT_URL]]];
        }
        
        //(always) exit
        [NSApplication.sharedApplication terminate:self];
    }
    
    //Apple: item's w/ System Extensions must be run from /Applications 🤷🏻‍♂️
    // ...so offer to move (copy) it there & relaunch
    if(![NSBundle.mainBundle.bundlePath hasPrefix:@"/Applications/"])
    {
        //dbg msg
        os_log_debug(logHandle, "LuLu running from %{public}@, not from within /Applications", NSBundle.mainBundle.bundlePath);
        
        //show alert
        // default button: move & relaunch
        if(NSAlertFirstButtonReturn == showAlert(NSAlertStyleInformational, NSLocalizedString(@"LuLu must run from within /Applications\r\n", @"LuLu must run from within /Applications\r\n"), NSLocalizedString(@"Move it to /Applications and relaunch?", @"Move it to /Applications and relaunch?"), @[NSLocalizedString(@"Move & Relaunch", @"Move & Relaunch"), NSLocalizedString(@"Quit", @"Quit")]))
        {
            //move & relaunch
            // on success, this relaunches (the new copy) then exits
            [self moveToApplicationsAndRelaunch];
        }
        
        //exit
        [NSApplication.sharedApplication terminate:self];
    }
    
    //first time?
    // show/walk thru welcome screen(s)
    // ...will call back here to complete initializations
    if(YES == [self isFirstTime])
    {
        //dbg msg
        os_log_debug(logHandle, "first launch, will kick off welcome window(s)");
        
        //alloc window controller
        welcomeWindowController = [[WelcomeWindowController alloc] initWithWindowNibName:@"Welcome"];
        
        //set activation policy
        [self setActivationPolicy];
        
        //show window
        [self.welcomeWindowController showWindow:self];
        
        //make front
        [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
        
        //make window front
        [self.startupWindowController.window makeKeyAndOrderFront:nil];
        
        //install (self as) login item
        if(YES != toggleLoginItem(NSBundle.mainBundle.bundleURL, ACTION_INSTALL_FLAG))
        {
            //err msg
            os_log_error(logHandle, "ERROR: failed to install self as login item");
            
        }
        //dbg msg
        else
        {
            os_log_debug(logHandle, "installed self as login item");
        }
    }
    
    //subsequent launches...
    // launch extension & complete initializations
    else
    {
        //dbg
        os_log_debug(logHandle, "subsequent launch...");
        
        //started by user?
        // show startup msg....
        if(YES == launchedByUser())
        {
            //dbg msg
            os_log_debug(logHandle, "showing startup window...");
            
            //alloc/init
            startupWindowController = [[StartupWindowController alloc] initWithWindowNibName:@"StartupWindowController"];
            
            //activate
            if(@available(macOS 14.0, *)) {
                [NSApp activate];
            }
            else
            {
                [NSApp activateIgnoringOtherApps:YES];
            }
            
            //make window front
            [self.startupWindowController.window makeKeyAndOrderFront:nil];
            
            //make it modal(ish)
            [self.startupWindowController.window setLevel:NSPopUpMenuWindowLevel];
            
            //show window
            [self.startupWindowController showWindow:nil];
        }
        
        //grab OS version
        version = NSProcessInfo.processInfo.operatingSystemVersion;

        //macOS 15
        // but less than 15.3? ...increase delay so users can see warning
        if(version.majorVersion == 15 && version.minorVersion < 3) {
            
            //3 seconds
            delay = 3;
        }
        
        //wait a few seconds, so that startup window can show
        // note: it stays up (spinning) until the extension is activated & the daemon has checked in
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_SEC), dispatch_get_main_queue(),
        ^{
            //taking a while
            // drop the startup window to a normal level
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (STARTUP_WINDOW_FLOAT_DURATION * NSEC_PER_SEC)), dispatch_get_main_queue(),
            ^{
                //still visible? demote
                if(YES == self.startupWindowController.window.isVisible)
                {
                    //dbg msg
                    os_log_debug(logHandle, "extension still starting/awaiting approval, dropping startup window to normal level");

                    //no longer float above other apps
                    self.startupWindowController.window.level = NSNormalWindowLevel;
                }
            });

            //(re)activate extension
            // this will call back to complete inits when done
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
            ^{
                //extension
                Extension* extension = nil;
                
                //wait semaphore
                dispatch_semaphore_t semaphore = 0;
                            
                //init extension object
                extension = [[Extension alloc] init];
                
                //init wait semaphore
                semaphore = dispatch_semaphore_create(0);
                
                //kick off extension activation request
                [extension toggleExtension:ACTION_ACTIVATE reply:^(NSError* error)
                {
                    //dbg msg
                    os_log_debug(logHandle, "extension 'activate' returned");
                    
                    //restart required?
                    if( (nil != error) &&
                        (YES == [error.domain isEqualToString:@BUNDLE_ID]) &&
                        (OSSystemExtensionRequestWillCompleteAfterReboot == error.code) )
                    {
                        //dbg msg
                        os_log(logHandle, "system extension update requires a restart");
                        
                        //show alert on main thread
                        dispatch_async(dispatch_get_main_queue(), ^{
                            
                            //show alert
                            showAlert(NSAlertStyleInformational, NSLocalizedString(@"Restart Required", @"Restart Required"), NSLocalizedString(@"LuLu's system extension update will complete after your Mac restarts.", @"LuLu's system extension update will complete after your Mac restarts."), @[NSLocalizedString(@"OK", @"OK")]);
                            
                            //exit
                            [NSApplication.sharedApplication terminate:self];
                            
                        });
                        
                        return;
                    }
                    
                    //error
                    if(error)
                    {
                        //err msg
                        os_log_error(logHandle, "ERROR: failed to activate extension");
                        
                        //show error on main thread
                        dispatch_async(dispatch_get_main_queue(), ^{
                            
                            //show alert
                            showAlert(NSAlertStyleCritical, NSLocalizedString(@"ERROR: activation failed", @"ERROR: activation failed"), NSLocalizedString(@"failed to activate system/network extension", @"failed to activate system/network extension"), @[NSLocalizedString(@"OK", @"OK")]);
                            
                            //exit
                            [NSApplication.sharedApplication terminate:self];
                            
                        });
                        
                        return;
                    }
                    
                    //dbg msg
                    os_log_debug(logHandle, "activated system extension, will now activate network filter...");
                    
                    //(always) activate network filter
                    // side affect is that it launches system extension
                    if(YES != [[[Extension alloc] init] toggleNetworkExtension:ACTION_ACTIVATE])
                    {
                        //err msg
                        os_log_error(logHandle, "ERROR: failed to activate network filter");
                        
                        //show alert/exit on main thread
                        dispatch_async(dispatch_get_main_queue(),
                        ^{
                            //show alert
                            showAlert(NSAlertStyleCritical, NSLocalizedString(@"ERROR: activation failed", @"ERROR: activation failed"), NSLocalizedString(@"failed to activate network filter",@"failed to activate network filter"), @[NSLocalizedString(@"OK", @"OK")]);
                            
                            //bye
                            [NSApplication.sharedApplication terminate:self];
                        });

                        //bail
                        // don't fall through to the 'isExtensionRunning' wait / completeInitialization while terminating
                        return;
                    }

                    //dbg msg
                    os_log_debug(logHandle, "network filter activated/enabled");
                    
                    //init XPC client
                    xpcDaemonClient = [[XPCDaemonClient alloc] init];
                    
                    //wait for the extension to (start &) check in
                    // if it doesn't, (once) deactivate & reactivate it, then wait again
                    // ...as an (in-place) upgrade can leave the extension running, but unreachable (XPC service never registered)
                    if(YES != [xpcDaemonClient waitForDaemon:DAEMON_READY_TIMEOUT])
                    {
                        //err msg
                        os_log_error(logHandle, "ERROR: extension didn't check in within %d seconds, will deactivate & reactivate", DAEMON_READY_TIMEOUT);
                        
                        //reactivate, re-enable network filter, and wait (again) for check in
                        if( (nil != [extension reactivate]) ||
                            (YES != [[[Extension alloc] init] toggleNetworkExtension:ACTION_ACTIVATE]) ||
                            (YES != [xpcDaemonClient waitForDaemon:DAEMON_READY_TIMEOUT]) )
                        {
                            //err msg
                            os_log_error(logHandle, "ERROR: extension (still) not responding ...will continue anyway");
                        }
                    }
                    
                    //(re)enable XPC error alerts
                    // (suppressed while waiting for the extension)
                    xpcDaemonClient.suppressXPCErrorAlert = NO;
                    
                    //dbg msg
                    os_log(logHandle, "%{public}@ is off and running", EXT_BUNDLE_ID);

                    //complete initialization on main thread
                    dispatch_async(dispatch_get_main_queue(), ^{

                        //(now) dismiss the startup window
                        // kept up 'til here, so it spins while the extension starts & the daemon checks in
                        fadeOut(self.startupWindowController.window, 1.0f);

                        //complete initializations
                        [self completeInitialization:nil];
                        
                    });
                        
                    //signal semaphore
                    dispatch_semaphore_signal(semaphore);
                    
                }];
                
                //dbg msg
                os_log_debug(logHandle, "waiting system extension & network filter activation...");
                
                //wait for extension semaphore
                dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
                
            });
        });
    }

bail:
    
    return;
}

//move (copy) app into /Applications & relaunch it (from there)
// invoked when LuLu was launched from elsewhere (e.g. ~/Downloads), as system extensions require /Applications
-(void)moveToApplicationsAndRelaunch
{
    //destination
    NSString* destination = nil;
    
    //error
    NSError* error = nil;
    
    //relaunch task
    NSTask* task = nil;
    
    //init destination
    destination = [@"/Applications" stringByAppendingPathComponent:APP_NAME];
    
    //dbg msg
    os_log_debug(logHandle, "moving %{public}@ to %{public}@", NSBundle.mainBundle.bundlePath, destination);
    
    //quit any other running LuLu
    // e.g. an older copy (in /Applications) that's about to be replaced
    for(NSRunningApplication* instance in [NSRunningApplication runningApplicationsWithBundleIdentifier:NSBundle.mainBundle.bundleIdentifier])
    {
        //skip self
        if(getpid() == instance.processIdentifier)
        {
            //skip
            continue;
        }
        
        //dbg msg
        os_log_debug(logHandle, "terminating other running instance: %{public}@ (pid: %d)", instance.bundleURL.path, instance.processIdentifier);
        
        //terminate
        [instance forceTerminate];
    }
    
    //remove any existing copy
    // move it to the trash (recoverable), rather than deleting it
    if(YES == [NSFileManager.defaultManager fileExistsAtPath:destination])
    {
        //trash
        if(YES != [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:destination] resultingItemURL:nil error:&error])
        {
            //err msg
            os_log_error(logHandle, "ERROR: failed to remove existing %{public}@ (error: %{public}@)", destination, error);
            
            //show alert
            showAlert(NSAlertStyleCritical, NSLocalizedString(@"ERROR: failed to move LuLu", @"ERROR: failed to move LuLu"), [NSString stringWithFormat:NSLocalizedString(@"Could not replace existing %@\r\n\r\n%@", @"Could not replace existing %@\r\n\r\n%@"), destination, error.localizedDescription], @[NSLocalizedString(@"OK", @"OK")]);
            
            //bail
            goto bail;
        }
    }
    
    //copy
    if(YES != [NSFileManager.defaultManager copyItemAtPath:NSBundle.mainBundle.bundlePath toPath:destination error:&error])
    {
        //err msg
        os_log_error(logHandle, "ERROR: failed to copy to %{public}@ (error: %{public}@)", destination, error);
        
        //show alert
        showAlert(NSAlertStyleCritical, NSLocalizedString(@"ERROR: failed to move LuLu", @"ERROR: failed to move LuLu"), [NSString stringWithFormat:NSLocalizedString(@"Could not copy to %@\r\n\r\n%@", @"Could not copy to %@\r\n\r\n%@"), destination, error.localizedDescription], @[NSLocalizedString(@"OK", @"OK")]);
        
        //bail
        goto bail;
    }
    
    //dbg msg
    os_log_debug(logHandle, "relaunching from %{public}@", destination);
    
    //relaunch (new copy)
    // via 'open -n', so the new instance starts while we're still exiting
    task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
    task.arguments = @[@"-n", @"-a", destination];
    if(YES != [task launchAndReturnError:&error])
    {
        //err msg
        os_log_error(logHandle, "ERROR: failed to relaunch %{public}@ (error: %{public}@)", destination, error);
        
        //show alert
        showAlert(NSAlertStyleCritical, NSLocalizedString(@"ERROR: failed to relaunch LuLu", @"ERROR: failed to relaunch LuLu"), [NSString stringWithFormat:NSLocalizedString(@"Could not launch %@\r\n\r\n%@", @"Could not launch %@\r\n\r\n%@"), destination, error.localizedDescription], @[NSLocalizedString(@"OK", @"OK")]);
        
        //bail
        goto bail;
    }
    
    //wait for 'open' to complete
    [task waitUntilExit];
    
    //exit (now)
    // nothing else has been initialized yet
    exit(0);
    
bail:
    
    return;
}

//first launch?
// check for install time(stamp)
-(BOOL)isFirstTime
{
   return (nil == [[NSMutableDictionary dictionaryWithContentsOfFile:[INSTALL_DIRECTORY stringByAppendingPathComponent:PREFS_FILE]] objectForKey:PREF_INSTALL_TIMESTAMP]);
}

//handle user double-clicks
// app is (likely) already running as login item, so show (or) activate window
-(BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)hasVisibleWindows
{
    //extension
    Extension* extension = nil;

    //init extension object
    extension = [[Extension alloc] init];
    
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked (hasVisibleWindows: %d)", __PRETTY_FUNCTION__, hasVisibleWindows);
    
    //extention isn't running?
    // show alert, otherwise things get confusing
    if(YES != [extension isExtensionRunning])
    {
        //show alert
        showAlert(NSAlertStyleInformational, NSLocalizedString(@"LuLu's Network Extension Is Not Running", @"LuLu's Network Extension Is Not Running"), NSLocalizedString(@"Extensions must be manually approved via System Settings (General > Login Items & Extensions > Network Extensions).",@"Extensions must be manually approved via System Settings (General > Login Items & Extensions > Network Extensions)."), @[NSLocalizedString(@"OK", @"OK")]);
        
        //bail
        goto bail;
    }
    
    //no visible window(s)
    // default to show preferences
    if(YES != hasVisibleWindows)
    {
        //show prefs
        [self showPreferences:nil];
    }
    
bail:
    
    return NO;
}

//'rules' menu item handler
// alloc and show rules window
-(IBAction)showRules:(id)sender
{
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //alloc rules window controller
    if(nil == self.rulesWindowController)
    {
        //alloc
        rulesWindowController = [[RulesWindowController alloc] initWithWindowNibName:@"Rules"];
    }
    
    //configure (UI)
    [self.rulesWindowController configure];
    
    //make active
    [self makeActive:self.rulesWindowController];
    
    return;
}

//'preferences' menu item handler
// alloc and show preferences window
-(void)showPreferences:(NSString*)itemID
{
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked with %@", __PRETTY_FUNCTION__, itemID);
    
    //alloc prefs window controller
    if(nil == self.prefsWindowController)
    {
        //alloc
        prefsWindowController = [[PrefsWindowController alloc] initWithWindowNibName:@"Preferences"];
    }

    //make active
    [self makeActive:self.prefsWindowController];
    
    //select tab
    [self.prefsWindowController switchTo:itemID];
    
    return;
}

//'about' menu item handler
// alloc/show the about window
-(IBAction)showAbout:(id)sender
{
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //alloc/init settings window
    if(nil == self.aboutWindowController)
    {
        //alloc/init
        aboutWindowController = [[AboutWindowController alloc] initWithWindowNibName:@"AboutWindow"];
    }
    
    //center window
    [self.aboutWindowController.window center];
    
    //show window
    [self.aboutWindowController showWindow:self];

    return;
}

//preferences changed
// for now, just check status bar icon setting
-(void)preferencesChanged:(NSDictionary*)preferences
{
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //trigger rules reload, because some prefs influence how rules are displayed
    [[NSNotificationCenter defaultCenter] postNotificationName:RULES_CHANGED object:nil userInfo:nil];
    
    //update status bar
    [self toggleIcon:preferences];
    
    return;
}

//profiles changed
// update preferences window and status bar menu
-(void)profilesChanged
{
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //tell preferences window
    [self.prefsWindowController reload];
    
    //tell status menu
    [self.statusBarItemController setProfile];

    return;
}

//close window handler
// close rules || pref window
-(IBAction)closeWindow:(id)sender
{
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //key window
    NSWindow *keyWindow = nil;
    
    //get key window
    keyWindow = [[NSApplication sharedApplication] keyWindow];
    
    //close
    // but only for rules/pref/about window
    if( (keyWindow != self.aboutWindowController.window) &&
        (keyWindow != self.prefsWindowController.window) &&
        (keyWindow != self.rulesWindowController.window) )
    {
        //dbg msg
        os_log_debug(logHandle, "key window is not rules or pref window, so ignoring...");
        
        //ignore
        goto bail;
    }
    
    //close
    [keyWindow close];
    
    //set activation policy
    [self setActivationPolicy];
    
bail:
    
    return;
}

//make a window control/window front/active
-(void)makeActive:(NSWindowController*)windowController
{
    //make foreground
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    
    //center
    [windowController.window center];
    
    //make it key window
    [windowController.window makeKeyAndOrderFront:self];
    
    //front
    [windowController.window orderFrontRegardless];
        
    //show it
    [windowController showWindow:self];
    
    //activate
    if(@available(macOS 14.0, *)) {
        [NSApp activate];
    }
    else
    {
        [NSApp activateIgnoringOtherApps:YES];
    }
    
    //activate ...more!
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
    
    return;
}

//toggle (status) bar icon
-(void)toggleIcon:(NSDictionary*)preferences
{
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //should run with icon?
    // init (if needed) and show status bar item
    if(YES != [preferences[PREF_NO_ICON_MODE] boolValue])
    {
        //not yet initialized?
        if(nil == self.statusBarItemController)
        {
            //dbg msg
            os_log_debug(logHandle, "initializing status bar item/menu");

            //alloc/load status bar icon/menu
            statusBarItemController = [[StatusBarItem alloc] init:self.statusMenu preferences:(NSDictionary*)preferences];

            //done
            goto bail;
        }

        //already showing?
        if(nil != self.statusBarItemController.statusItem)
        {
            //bail
            goto bail;
        }
        
        //dbg msg
        os_log_debug(logHandle, "creating status bar item");
        
        //show status bar item
        [self.statusBarItemController createStatusItem];
    }
    
    //run without icon
    // remove status bar item (keep controller alive for main menu)
    else
    {
        //dbg msg
        os_log_debug(logHandle, "removing status bar item");
        
        //already removed?
        if(nil == self.statusBarItemController.statusItem)
        {
            //bail
            goto bail;
        }
        
        //remove status item
        [self.statusBarItemController removeStatusItem];
    }
    
bail:
    
    return;
}

//set app foreground/background
-(void)setActivationPolicy
{
    //visible window
    BOOL visibleWindow = NO;
    
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //find any visible windows
    for(NSWindow* window in NSApp.windows)
    {
        //visible window?
        // that's not status bar?
        if( (YES == window.isVisible) &&
            (YES != [window.className isEqualToString:@"_NSPopoverWindow"]) &&
            (YES != [window.className isEqualToString:@"NSStatusBarWindow"]) )
        {
            //set flag
            visibleWindow = YES;
            
            //done
            break;
        }
    }
    
    //any windows?
    // bring app to foreground
    if(YES == visibleWindow)
    {
        //dbg msg
        os_log_debug(logHandle, "window(s) visible, setting policy: NSApplicationActivationPolicyRegular");
        
        //foreground
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    }
    
    //no more windows
    // send app to background
    else
    {
        //dbg msg
        os_log_debug(logHandle, "window(s) not visible, setting policy: NSApplicationActivationPolicyAccessory");
        
        //background
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
    
    return;
}

//finish up initializations
// includes enabling network ext if user hasn't disabled
-(void)completeInitialization:(NSDictionary*)initialPreferences
{
    //preferences
    NSDictionary* preferences = nil;
       
    //dbg msg
    os_log_debug(logHandle, "method '%s' invoked", __PRETTY_FUNCTION__);
    
    //alloc array for alert (windows)
    alerts = [NSMutableDictionary dictionary];
    
    //init extension comms
    // establishes connection to extension
    // note: may already be initialized (& waited on) during launch, so don't toss that connection
    if(nil == xpcDaemonClient) xpcDaemonClient = [[XPCDaemonClient alloc] init];

    //initial prefs?
    // send to extension
    if(nil != initialPreferences)
    {
        //set prefs
        [xpcDaemonClient updatePreferences:initialPreferences];
    }
    
    //always (reset) disabled
    // always want enabled on (restart)
    preferences = [xpcDaemonClient updatePreferences:@{PREF_IS_DISABLED:@NO}];
    
    //dbg msg
    os_log_debug(logHandle, "loaded preferences %{public}@", preferences);
    
    //init menu controller (populates main menu, and status bar icon unless in 'no icon' mode)
    statusBarItemController = [[StatusBarItem alloc] init:self.statusMenu preferences:(NSDictionary*)preferences];

    //dbg msg
    os_log_debug(logHandle, "initialized menus (no icon mode: %d)", [preferences[PREF_NO_ICON_MODE] boolValue]);
    
    //cleanup any expired/temp rules
    [xpcDaemonClient cleanupRules:NO];
    
    //automatically check for updates?
    // skipped if launched by user (e.g. first time run)
    if( (YES != launchedByUser()) &&
        (YES != [preferences[PREF_NO_UPDATE_MODE] boolValue]) )
    {
        //after a 30 seconds
        // check for updates in background
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^
        {
            //dbg msg
            os_log_debug(logHandle, "checking for update...");
           
            //check
            [self check4Update];
       });
    }

    //rules were (passively) created while LuLu wasn't running/no user was logged in?
    // clear flag, then tell user
    if(YES == [preferences[PREF_AWAY_RULES] boolValue])
    {
        //clear
        [xpcDaemonClient updatePreferences:@{PREF_AWAY_RULES:@NO}];

        //tell user
        // async, so as not to hold up initialization
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showAwayRulesAlert];
        });
    }
    
    return;
}

//tell user that rules were (passively) created while LuLu wasn't running
// ...and (if they want) show them
-(void)showAwayRulesAlert
{
    //show alert
    NSModalResponse response = showAlert(NSAlertStyleInformational, NSLocalizedString(@"Rules Were Created While LuLu Wasn't Running", @"Rules Were Created While LuLu Wasn't Running"), NSLocalizedString(@"Programs made connections while LuLu wasn't running (or no user was logged in).\r\nThese were allowed, and rules were created for you to review.", @"Programs made connections while LuLu wasn't running (or no user was logged in).\r\nThese were allowed, and rules were created for you to review."), @[NSLocalizedString(@"Show Rules", @"Show Rules"), NSLocalizedString(@"OK", @"OK")]);

    //show (passive) rules
    if(NSAlertFirstButtonReturn == response)
    {
        [self showRules:nil];
        [self.rulesWindowController showView:RULE_TYPE_PASSIVE];
    }

    return;
}

//check for update
-(void)check4Update
{
    //update obj
    Update* update = nil;
    
    //init update obj
    update = [[Update alloc] init];
    
    //check for update
    // automatic check, so use 'stable' channel (products.json)
    [update checkForUpdate:Update_Channel_Stable completionHandler:^(NSUInteger result, NSString* newVersion, NSString* url) {
        
        //handle response
        // new version, show popup
        switch(result)
        {
            //error
            case Update_Error:
                os_log_error(logHandle, "ERROR: update check failed");
                break;
                
            //no updates
            case Update_None:
                os_log_debug(logHandle, "no updates available");
                break;
                
            //this version of macOS, not supported
            case Update_NotSupported:
                
                //dbg msg
                os_log_debug(logHandle, "update available, but not for this version of macOS");
                break;
                
            //new version
            // show update window
            case Update_Available:
                
                //dbg msg
                os_log_debug(logHandle, "a new version (%@) is available", newVersion);

                //alloc update window
                self.updateWindowController = [[UpdateWindowController alloc] initWithWindowNibName:@"UpdateWindow"];
                
                //configure
                [self.updateWindowController configure:[NSString stringWithFormat:NSLocalizedString(@"a new version (%@) is available!",@"a new version (%@) is available!"), newVersion] url:url];

                //center window
                [self.updateWindowController.window center];
                
                //show it
                [self.updateWindowController showWindow:self];
                
                //invoke function in background that will make window modal
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    
                    //make modal
                    makeModal(self.updateWindowController);
                    
                });
            
                break;
        }
    
    }];
    
    return;
}

//quit button handler
// do any cleanup, then exit
-(IBAction)quit:(id)sender
{
    //response
    NSModalResponse response = 0;
    
    //dbg msg
    os_log_debug(logHandle, "function '%s' invoked", __PRETTY_FUNCTION__);
    
    //show alert
    response = showAlert(NSAlertStyleInformational, NSLocalizedString(@"Quit LuLu?", @"Quit LuLu?"), NSLocalizedString(@"...this will terminate LuLu, until the next time you log in.", @"...this will terminate LuLu, until the next time you log in."), @[NSLocalizedString(@"Quit", @"Quit"), NSLocalizedString(@"Cancel", @"Cancel")]);
    
    //show alert
    // cancel? ignore
    if(NSAlertSecondButtonReturn == response)
    {
         //dbg msg
         os_log_debug(logHandle, "user canceled quitting");
         
         //(re)background
         [self setActivationPolicy];
    }
    //ok
    // user wants to quit!
    else
    {
        //dbg msg
        os_log_debug(logHandle, "user confirmed quit");
        
        //slight delay to let alert dismiss
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{

            //toggle off the network filter on a background queue
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{

                //turn the firewall off
                // disable the network filter so LuLu stops filtering (user's expectation on quit)
                [[[Extension alloc] init] toggleNetworkExtension:ACTION_DEACTIVATE];

                //back to main for quit + terminate
                dispatch_async(dispatch_get_main_queue(), ^{

                    //config obj
                    Configure* configure = [[Configure alloc] init];

                    //quit
                    // leave the system extension activated (don't deactivate -> no re-approval on update)
                    [configure quit:NO];

                    //and terminate
                    [NSApplication.sharedApplication terminate:self];
                });
            });
        });
    }
    
    return;
}

//uninstall menu handler
// cleanup all the thingz!
-(IBAction)uninstall:(id)sender
{
    //response
    NSModalResponse response = 0;
    
    //config obj
    Configure* configure = nil;
    
    //show alert
    response = showAlert(NSAlertStyleInformational, NSLocalizedString(@"Uninstall LuLu?", @"Uninstall LuLu?"), NSLocalizedString(@"...this will fully remove LuLu from your Mac", @"...this will fully remove LuLu from your Mac"), @[NSLocalizedString(@"Uninstall", @"Uninstall"), NSLocalizedString(@"Cancel", @"Cancel")]);
    
    //cancel? ignore
    if(NSAlertSecondButtonReturn == response)
    {
         //dbg msg
         os_log_debug(logHandle, "user canceled uninstalling");
         
         //(re)background
         [self setActivationPolicy];
    }
    //ok
    // user wants to uninstall!
    else
    {
        //dbg msg
        os_log_debug(logHandle, "user confirmed uninstall");
        
        //init
        configure = [[Configure alloc] init];
        
        //quit
        if(YES != [configure uninstall])
        {
            //err msg
            os_log_error(logHandle, "ERROR: uninstall failed");
        }
        
        //and terminate
        [NSApplication.sharedApplication terminate:self];
    }
            
bail:
    
    return;
}


@end

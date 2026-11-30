//
//  file: StatusBarMenu.h
//  project: lulu (login item)
//  description: menu handler for status bar icon (header)
//
//  created by Patrick Wardle
//  copyright (c) 2017 Objective-See. All rights reserved.
//


@import Cocoa;
@import OSLog;

#import "RulesMenuController.h"

@interface StatusBarItem : NSObject <NSPopoverDelegate, NSMenuDelegate>
{

}

//status item
@property(nonatomic, strong, readwrite)NSStatusItem* statusItem;

//status menu
@property(nonatomic, strong)NSMenu* statusMenu;

//main menu mirrors (app menu, profiles menu, and profiles switch item)
@property(nonatomic, weak)NSMenu* mainAppMenu;
@property(nonatomic, weak)NSMenu* mainProfilesMenu;
@property(nonatomic, weak)NSMenuItem* mainProfileSwitchMenuItem;

//rules (sub)menu handler
@property(nonatomic, retain)RulesMenuController* rulesMenuController;

//popover
@property(retain, nonatomic)NSPopover* popover;

//(global) click monitor
// closes the popover when the status item is clicked
@property(nonatomic, strong)id clickMonitor;

//disabled flag
@property BOOL isDisabled;

/* METHODS */

//create status item
-(void)createStatusItem;

//remove status item
-(void)removeStatusItem;

//init
-(id)init:(NSMenu*)menu preferences:(NSDictionary*)preferences;

//set to current profile
-(void)setProfile;

@end

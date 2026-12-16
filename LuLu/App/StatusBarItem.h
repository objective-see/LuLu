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
#import "TrafficMonitor.h"

@interface StatusBarItem : NSObject <NSPopoverDelegate, NSMenuDelegate>
{

}

//status item
@property(nonatomic, strong, readwrite)NSStatusItem* statusItem;

//rules (sub)menu handler
@property(nonatomic, retain)RulesMenuController* rulesMenuController;

//popover
@property(retain, nonatomic)NSPopover* popover;

//(global) click monitor
// closes the popover when the status item is clicked
@property(nonatomic, strong)id clickMonitor;

//disabled flag
@property BOOL isDisabled;

//network traffic
@property(nonatomic, assign) BOOL trafficEnabled;
@property(nonatomic, strong) TrafficMonitor* trafficMonitor;
@property(nonatomic, retain) NSPopover* trafficPopover;
@property(nonatomic, strong) NSMenuItem* trafficMenuItem;
@property(nonatomic, strong) NSMenuItem* trafficGraphMenuItem;

/* METHODS */

//remove status item
-(void)removeStatusItem;

//init
-(id)init:(NSMenu*)menu preferences:(NSDictionary*)preferences;

//set to current profile
-(void)setProfile;

//enable/disable network traffic display
-(void)updateTrafficDisplay:(BOOL)enabled;

//show network traffic graph
-(void)showTrafficGraph;

@end

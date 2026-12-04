//
//  file: CLI.h
//  project: LuLu (main app)
//  description: read-only cmdline queries: '-rules' and '-explain' (header)
//
//  note: these never change anything, and never talk to the network extension (no XPC)
//        they only read the rules/preferences files LuLu already writes world-readable (0644)
//

#ifndef CLI_h
#define CLI_h

@import Foundation;

/* FUNCTIONS */

//is cmdline query?
// '-rules' or '-explain'
BOOL cliIsQuery(NSArray* arguments);

//run cmdline query
// returns exit status (0: ok, -1: error)
int cliQuery(NSArray* arguments);

//path of the active rules file
// honors the current profile, like -[Rules getPath]
NSString* cliRulesPath(NSDictionary* defaultPreferences);

//load (unarchive) rules from disk
// same allowed classes as -[Rules unarchiveRulesData:]
NSDictionary* cliLoadRules(NSString* path, NSError** error);

//convert rules to JSON
// same format (and filtering) as 'Rules -> Export...'
NSString* cliRulesToJSON(NSDictionary* rules, BOOL userOnly);

//generate an item's rule key from its path
// static code signing info + -[Rule generateKey], i.e. the same algorithm the extension uses
NSString* cliKeyForPath(NSString* path);

//explain which saved rule would match an (app, endpoint, port)
// mirrors the precedence in -[Rules find:flow:] (global, directory, then item rules; exact > partial > any)
// endpointNames: what LuLu would see for the flow (e.g. host name and/or remote IP)
NSDictionary* cliExplain(NSDictionary* rules, NSString* key, NSString* path, NSArray<NSString*>* endpointNames, NSString* port);

#endif /* CLI_h */

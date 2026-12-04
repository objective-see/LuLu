//
//  file: test_cli.m
//  project: LuLu (main app)
//  description: offline tests for the read-only cmdline queries ('-rules', '-explain')
//               (uses synthetic rules only; never reads /Library/Objective-See/LuLu)
//

@import OSLog;
@import Foundation;

#import "CLI.h"
#import "Rule.h"
#import "consts.h"

//log handle
os_log_t logHandle = nil;

//counters
static int passed = 0;
static int failed = 0;

//check
#define CHECK(condition, name) do { if(condition) { passed++; printf("  ok    %s\n", name); } else { failed++; printf("  FAIL  %s\n", name); } } while(0)

//make a rule
// via the import path ('initFromJSON:'), so fixtures look exactly like imported rules
static Rule* makeRule(NSString* key, NSString* path, NSString* addr, NSString* port, int action, NSDictionary* extra)
{
    NSMutableDictionary* info = [@{@"key": key, @"uuid": [[NSUUID UUID] UUIDString], @"path": path, @"name": path.lastPathComponent,
                                   @"endpointAddr": addr, @"endpointPort": port, @"type": @(RULE_TYPE_USER), @"scope": @(ACTION_SCOPE_ENDPOINT),
                                   @"action": @(action), @"creation": @"2026-01-01T00:00:00+0000"} mutableCopy];
    [info addEntriesFromDictionary:extra ?: @{}];

    return [[Rule alloc] initFromJSON:info];
}

//rules dictionary, as LuLu stores it: key -> { rules: [...] }
static NSMutableDictionary* makeRules(NSArray<Rule*>* list)
{
    NSMutableDictionary* rules = [NSMutableDictionary dictionary];
    for(Rule* rule in list)
    {
        if(nil == rules[rule.key]) rules[rule.key] = [@{KEY_RULES: [NSMutableArray array], KEY_PATHS: [NSMutableSet set]} mutableCopy];
        [rules[rule.key][KEY_RULES] addObject:rule];
    }
    return rules;
}

//verdict & matched endpoint of an explain
static NSString* explainVerdict(NSDictionary* rules, NSString* key, NSString* path, NSArray* names, NSString* port)
{
    NSDictionary* result = cliExplain(rules, key, path, names, port);
    id match = result[@"match"];

    return [NSString stringWithFormat:@"%@ %@", result[@"verdict"], (match == [NSNull null]) ? @"-" : [NSString stringWithFormat:@"%@:%@", match[@"endpointAddr"], match[@"endpointPort"]]];
}

static void testRulesPath(void)
{
    printf("rules path\n");
    CHECK([cliRulesPath(nil) isEqualToString:@"/Library/Objective-See/LuLu/rules.plist"], "default location");
    CHECK([cliRulesPath(@{PREF_CURRENT_PROFILE: @"/Library/Objective-See/LuLu/Profiles/Work"}) isEqualToString:@"/Library/Objective-See/LuLu/Profiles/Work/rules.plist"], "current profile");
}

static void testLoadAndExport(void)
{
    printf("load & export\n");

    NSString* app = @"/Applications/Example.app/Contents/MacOS/Example";
    NSMutableDictionary* rules = makeRules(@[
        makeRule(@"com.example.app:Developer ID Application: Example (ABCDE12345)", app, @"example.com", @"443", RULE_STATE_ALLOW, nil),
        makeRule(@"com.example.app:Developer ID Application: Example (ABCDE12345)", app, @"*", @"*", RULE_STATE_BLOCK, nil),
        makeRule(@"com.apple.curl", @"/usr/bin/curl", @"*", @"*", RULE_STATE_ALLOW, @{@"type": @(RULE_TYPE_DEFAULT)}),
    ]);

    //write as LuLu does (secure-coded keyed archive), then load
    NSString* file = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"lulu-cli-test-%d.plist", getpid()]];
    NSData* archive = [NSKeyedArchiver archivedDataWithRootObject:rules requiringSecureCoding:YES error:NULL];
    [archive writeToFile:file atomically:YES];

    NSError* error = nil;
    NSDictionary* loaded = cliLoadRules(file, &error);
    [[NSFileManager defaultManager] removeItemAtPath:file error:NULL];
    CHECK(2 == loaded.count, "loads all items");
    CHECK(nil == cliLoadRules(@"/nonexistent/rules.plist", &error) && nil != error, "missing file is an error");

    //export is valid JSON, and every rule can be re-imported
    NSDictionary* exported = [NSJSONSerialization JSONObjectWithData:[cliRulesToJSON(loaded, NO) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    CHECK(2 == exported.count && 2 == [exported[@"com.example.app:Developer ID Application: Example (ABCDE12345)"] count], "export is valid JSON");

    BOOL imports = YES;
    for(NSString* key in exported) for(NSDictionary* info in exported[key]) imports &= (nil != [[Rule alloc] initFromJSON:info]);
    CHECK(imports, "every exported rule passes the import parser");

    //user only
    NSDictionary* userOnly = [NSJSONSerialization JSONObjectWithData:[cliRulesToJSON(loaded, YES) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    CHECK(1 == userOnly.count && nil == userOnly[@"com.apple.curl"], "-userOnly skips non-user rules");

}

static void testExplain(void)
{
    printf("explain (mirrors -[Rules find:flow:])\n");

    NSString* key = @"com.example.browser:Developer ID Application: Example (ABCDE12345)";
    NSString* app = @"/Applications/Browser.app";
    NSString* helper = @"/Applications/Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper";

    //a broad 'allow a range, block the rest' rule set (the kind that silently breaks WebRTC)
    NSDictionary* rules = makeRules(@[
        makeRule(key, app, @"198.51.100.0/24", @"*", RULE_STATE_ALLOW, @{@"isEndpointAddrRegex": @(EndpointTypeCIDR)}),
        makeRule(key, app, @"*", @"*", RULE_STATE_BLOCK, nil),
    ]);
    CHECK([explainVerdict(rules, key, app, @[@"198.51.100.7"], @"3478") isEqualToString:@"allow 198.51.100.0/24:*"], "partial (CIDR) beats any");
    CHECK([explainVerdict(rules, key, app, @[@"203.0.113.9"], @"3478") isEqualToString:@"block *:*"], "outside the range: any (block)");
    CHECK([explainVerdict(rules, key, app, @[@"stun.example.net", @"198.51.100.7"], @"3478") isEqualToString:@"allow 198.51.100.0/24:*"], "host + IP: IP checked against CIDR");

    //exact beats partial, regardless of order
    rules = makeRules(@[
        makeRule(key, app, @"example.com", @"443", RULE_STATE_ALLOW, nil),
        makeRule(key, app, @"example.com", @"*", RULE_STATE_BLOCK, nil),
    ]);
    CHECK([explainVerdict(rules, key, app, @[@"example.com"], @"443") isEqualToString:@"allow example.com:443"], "exact beats partial");
    CHECK([explainVerdict(rules, key, app, @[@"EXAMPLE.com"], @"80") isEqualToString:@"block example.com:*"], "case-insensitive partial");

    //within a tier, item rules (checked last) win over global ones
    rules = makeRules(@[
        makeRule(VALUE_ANY, VALUE_ANY, @"*", @"*", RULE_STATE_ALLOW, nil),
        makeRule(key, app, @"*", @"*", RULE_STATE_BLOCK, nil),
    ]);
    CHECK([explainVerdict(rules, key, app, @[@"example.com"], @"443") isEqualToString:@"block *:*"], "item 'any' overrides global 'any'");
    CHECK([explainVerdict(rules, @"other", @"/usr/bin/other", @[@"example.com"], @"443") isEqualToString:@"allow *:*"], "global applies to other items");

    //directory rules apply to everything under the directory
    rules = makeRules(@[ makeRule(@"/Applications/Browser.app/*", @"/Applications/Browser.app/*", @"*", @"*", RULE_STATE_BLOCK, nil) ]);
    CHECK([explainVerdict(rules, @"helper-key", helper, @[@"example.com"], @"443") isEqualToString:@"block *:*"], "directory rule covers helper");
    CHECK([explainVerdict(rules, @"other", @"/Applications/Other.app/Contents/MacOS/Other", @[@"example.com"], @"443") hasPrefix:@"no saved rule matches"], "directory rule doesn't cover others");
    CHECK([explainVerdict(rules, @"browser-key", app, @[@"example.com"], @"443") hasPrefix:@"no saved rule matches"], "'X.app/*' doesn't cover the app (bundle) itself");
    
    //overlapping directory rules are flagged (the extension's order is unspecified)
    rules = makeRules(@[ makeRule(@"/Applications/*", @"/Applications/*", @"*", @"*", RULE_STATE_ALLOW, nil),
                         makeRule(@"/Applications/Browser.app/*", @"/Applications/Browser.app/*", @"*", @"*", RULE_STATE_BLOCK, nil) ]);
    CHECK([[cliExplain(rules, @"helper-key", helper, @[@"example.com"], @"443")[@"notes"] componentsJoinedByString:@" "] containsString:@"more than one directory"], "overlapping directory rules are flagged");
    
    //matched rule is reported in full, even w/ characters -toJSON doesn't escape
    rules = makeRules(@[ makeRule(@"/tmp/odd \"name\"", @"/tmp/odd \"name\"", @"*", @"*", RULE_STATE_BLOCK, nil) ]);
    NSDictionary* odd = cliExplain(rules, @"/tmp/odd \"name\"", @"/tmp/odd \"name\"", @[@"example.com"], @"443")[@"match"];
    CHECK([odd[@"path"] isEqualToString:@"/tmp/odd \"name\""] && [odd[@"endpointPort"] isEqualToString:@"*"] && nil != [NSJSONSerialization dataWithJSONObject:odd options:0 error:NULL], "matched rule reported in full (needs escaping)");

    //disabled & expired rules are skipped
    rules = makeRules(@[
        makeRule(key, app, @"*", @"*", RULE_STATE_BLOCK, @{@"isDisabled": @1}),
        makeRule(key, app, @"*", @"443", RULE_STATE_BLOCK, @{@"expiration": @"2020-01-01T00:00:00+0000"}),
    ]);
    CHECK([explainVerdict(rules, key, app, @[@"example.com"], @"443") hasPrefix:@"no saved rule matches"], "disabled and expired rules skipped");

    //'0.0.0.0/0' only matches IPv4, '::/0' only IPv6
    rules = makeRules(@[ makeRule(key, app, @"0.0.0.0/0", @"*", RULE_STATE_BLOCK, nil) ]);
    CHECK([explainVerdict(rules, key, app, @[@"203.0.113.9"], @"443") isEqualToString:@"block 0.0.0.0/0:*"], "0.0.0.0/0 matches IPv4");
    CHECK([explainVerdict(rules, key, app, @[@"2001:db8::1"], @"443") hasPrefix:@"no saved rule matches"], "0.0.0.0/0 doesn't match IPv6");

    //rules saved under the path, while the item has a signing key: no match, but flagged
    rules = makeRules(@[ makeRule(app, app, @"*", @"*", RULE_STATE_BLOCK, nil) ]);
    NSDictionary* result = cliExplain(rules, key, app, @[@"example.com"], @"443");
    CHECK([NSNull null] == result[@"match"] && [[result[@"notes"] componentsJoinedByString:@" "] containsString:@"rules under its path"], "path-keyed rules are flagged, not matched");

    //globs
    rules = makeRules(@[ makeRule(key, app, @"*.example.com", @"*", RULE_STATE_ALLOW, @{@"isEndpointAddrRegex": @(EndpointTypeGlob)}) ]);
    CHECK([explainVerdict(rules, key, app, @[@"api.example.com"], @"443") isEqualToString:@"allow *.example.com:*"], "glob matches subdomain");
    CHECK([explainVerdict(rules, key, app, @[@"example.org"], @"443") hasPrefix:@"no saved rule matches"], "glob doesn't match other domain");
}

//run a query, capturing its output
static int captureQuery(NSArray* arguments, NSString** output)
{
    NSString* file = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"lulu-cli-output-%d.txt", getpid()]];
    
    fflush(stdout);
    int saved = dup(STDOUT_FILENO);
    freopen(file.UTF8String, "w", stdout);
    int status = cliQuery(arguments);
    fflush(stdout);
    dup2(saved, STDOUT_FILENO);
    close(saved);
    
    if(NULL != output) *output = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:file error:NULL];
    
    return status;
}

//run a query, w/ its output dropped
static int quietQuery(NSArray* arguments)
{
    return captureQuery(arguments, NULL);
}

static void testQuery(void)
{
    printf("cmdline queries\n");
    
    CHECK(YES == cliIsQuery(@[@"LuLu", @"-rules"]) && YES == cliIsQuery(@[@"LuLu", @"-explain"]), "'-rules' and '-explain' are queries");
    CHECK(NO == cliIsQuery(@[@"LuLu"]) && NO == cliIsQuery(@[@"LuLu", @"-install"]) && NO == cliIsQuery(@[@"LuLu", @"-quit", @"-rules"]), "nothing else is");
    
    //rules file
    NSString* file = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"lulu-cli-query-%d.plist", getpid()]];
    NSDictionary* rules = makeRules(@[ makeRule(@"/usr/bin/true", @"/usr/bin/true", @"*", @"*", RULE_STATE_BLOCK, nil) ]);
    [[NSKeyedArchiver archivedDataWithRootObject:rules requiringSecureCoding:YES error:NULL] writeToFile:file atomically:YES];
    
    CHECK(0 == quietQuery(@[@"LuLu", @"-rules", @"-file", file]), "-rules -file <file>");
    CHECK(0 == quietQuery(@[@"LuLu", @"-rules", @"-userOnly", @"-file", file]), "-rules -userOnly");
    CHECK(0 == quietQuery(@[@"LuLu", @"-explain", @"/usr/bin/true", @"example.com", @"443", @"-ip", @"203.0.113.9", @"-file", file]), "-explain <path> <host> <port> -ip <ip>");
    CHECK(-1 == quietQuery(@[@"LuLu", @"-explain", @"/usr/bin/true", @"example.com", @"-file", file]), "-explain w/ missing port fails");
    CHECK(-1 == quietQuery(@[@"LuLu", @"-rules", @"extra", @"-file", file]), "-rules w/ extra argument fails");
    CHECK(-1 == quietQuery(@[@"LuLu", @"-rules", @"-file", @"/nonexistent/rules.plist"]), "missing rules file fails");
    CHECK(-1 == quietQuery(@[@"LuLu", @"-rules", @"-file"]), "-file w/o a value fails (no fallback to the live rules)");
    CHECK(-1 == quietQuery(@[@"LuLu", @"-rules", @"-useronly", @"-file", file]), "unknown flag fails");
    
    //an (unsigned) app is keyed & matched by its bundle path, as the extension sees it (SecCodeCopyPath)
    // ...not by its executable's path
    NSString* bundle = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"lulu-cli-%d/Foo.app", getpid()]];
    bundle = [NSURL fileURLWithPath:bundle].URLByResolvingSymlinksInPath.path;
    [[NSFileManager defaultManager] createDirectoryAtPath:[bundle stringByAppendingPathComponent:@"Contents/MacOS"] withIntermediateDirectories:YES attributes:nil error:NULL];
    [@{@"CFBundleExecutable": @"Foo", @"CFBundleIdentifier": @"com.example.foo"} writeToFile:[bundle stringByAppendingPathComponent:@"Contents/Info.plist"] atomically:YES];
    [[NSFileManager defaultManager] createFileAtPath:[bundle stringByAppendingPathComponent:@"Contents/MacOS/Foo"] contents:[NSData data] attributes:@{NSFilePosixPermissions: @0755}];
    rules = makeRules(@[ makeRule(bundle, bundle, @"*", @"*", RULE_STATE_BLOCK, nil) ]);
    [[NSKeyedArchiver archivedDataWithRootObject:rules requiringSecureCoding:YES error:NULL] writeToFile:file atomically:YES];
    
    NSString* output = nil;
    captureQuery(@[@"LuLu", @"-explain", bundle, @"203.0.113.9", @"443", @"-file", file], &output);
    NSDictionary* result = [NSJSONSerialization JSONObjectWithData:[output dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    CHECK([result[@"verdict"] isEqualToString:@"block"] && [result[@"key"] isEqualToString:bundle], "app bundle is matched by its bundle path");
    
    [[NSFileManager defaultManager] removeItemAtPath:[bundle stringByDeletingLastPathComponent] error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:file error:NULL];
}

int main(int argc, const char * argv[])
{
    @autoreleasepool
    {
        logHandle = os_log_create("com.objective-see.lulu", "cli-tests");

        testRulesPath();
        testLoadAndExport();
        testExplain();
        testQuery();

        printf("\n%d passed, %d failed\n", passed, failed);
    }
    return (0 == failed) ? 0 : 1;
}

//
//  test_traffic_formatter.m
//  LuLu
//
//  Tests for status bar network traffic rate formatting.
//

#import <Foundation/Foundation.h>
#import "../App/TrafficFormatter.h"

static int failures = 0;

static void expectEqual(NSString* actual, NSString* expected, NSString* name)
{
    if(YES == [actual isEqualToString:expected])
    {
        printf("✅ %s: %s\n", name.UTF8String, actual.UTF8String);
    }
    else
    {
        printf("❌ %s: expected '%s', got '%s'\n", name.UTF8String, expected.UTF8String, actual.UTF8String);
        failures++;
    }
}

int main(int argc, const char* argv[])
{
    @autoreleasepool
    {
        expectEqual([TrafficFormatter formatBytesPerSecond:0], @"0 B/s", @"zero");
        expectEqual([TrafficFormatter formatBytesPerSecond:512], @"512 B/s", @"bytes");
        expectEqual([TrafficFormatter formatBytesPerSecond:1536], @"1.5 KB/s", @"small kilobytes");
        expectEqual([TrafficFormatter formatBytesPerSecond:51200], @"50 KB/s", @"large kilobytes");
        expectEqual([TrafficFormatter formatBytesPerSecond:1048576], @"1.0 MB/s", @"small megabytes");
        expectEqual([TrafficFormatter formatBytesPerSecond:15728640], @"15 MB/s", @"large megabytes");
        expectEqual([TrafficFormatter formatBytesPerSecond:1073741824], @"1.0 GB/s", @"gigabytes");
        expectEqual([TrafficFormatter statusTitleForUpload:1536 download:1048576], @"↑1.5 KB/s ↓1.0 MB/s", @"status title");
    }

    return (0 == failures) ? 0 : 1;
}

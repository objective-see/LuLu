//
//  file: TrafficFormatter.m
//  project: lulu (main app)
//  description: formatting for network traffic rates
//

#import "TrafficFormatter.h"

@implementation TrafficFormatter

//format a byte-per-second rate (e.g. "1.2 MB/s")
+ (NSString*)formatBytesPerSecond:(uint64_t)bytesPerSecond
{
    //units
    NSArray<NSString*>* units = @[@"B/s", @"KB/s", @"MB/s", @"GB/s"];
    
    //value
    double value = (double)bytesPerSecond;
    
    //unit index
    NSUInteger unitIndex = 0;
    
    //scale
    while( (value >= 1024.0) && (unitIndex < (units.count - 1)) )
    {
        value /= 1024.0;
        unitIndex++;
    }
    
    //bytes (no decimals)
    if(0 == unitIndex)
    {
        return [NSString stringWithFormat:@"%llu %@", (unsigned long long)bytesPerSecond, units[unitIndex]];
    }
    
    //small values (single decimal)
    if(value < 10.0)
    {
        return [NSString stringWithFormat:@"%.1f %@", value, units[unitIndex]];
    }
    
    //larger values (no decimals)
    return [NSString stringWithFormat:@"%.0f %@", value, units[unitIndex]];
}

//compact status item title (e.g. "↑12 KB/s ↓1.2 MB/s")
+ (NSString*)statusTitleForUpload:(uint64_t)uploadBytesPerSecond download:(uint64_t)downloadBytesPerSecond
{
    return [NSString stringWithFormat:@"↑%@ ↓%@", [self formatBytesPerSecond:uploadBytesPerSecond], [self formatBytesPerSecond:downloadBytesPerSecond]];
}

@end

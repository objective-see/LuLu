//
//  file: TrafficFormatter.h
//  project: lulu (main app)
//  description: formatting for network traffic rates (header)
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TrafficFormatter : NSObject

//format a byte-per-second rate (e.g. "1.2 MB/s")
+ (NSString*)formatBytesPerSecond:(uint64_t)bytesPerSecond;

//compact status item title (e.g. "↑12 KB/s ↓1.2 MB/s")
+ (NSString*)statusTitleForUpload:(uint64_t)uploadBytesPerSecond download:(uint64_t)downloadBytesPerSecond;

@end

NS_ASSUME_NONNULL_END

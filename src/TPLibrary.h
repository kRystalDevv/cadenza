#import <Foundation/Foundation.h>
#import "TPModels.h"

extern NSString *const TPLibraryDidUpdateNotification;      // indexes replaced (main thread)
extern NSString *const TPLibraryScanProgressNotification;   // userInfo: count, total (NSNumber), done (NSNumber BOOL)

// File formats the player knows about. Add new extensions here when a decoder exists.
BOOL TPIsSupportedExtension(NSString *ext);

@interface TPLibrary : NSObject {
    NSArray *tracks;      // sorted by title
    NSArray *albums;      // sorted by title
    NSArray *artists;     // sorted by name
    NSDictionary *trackByPath;
    BOOL scanning;
    BOOL rescanPending;
    int scanCount;
    int scanTotal;        // files found by the current scan (0 while still looking for files)
    NSString *cachePath;
}
@property (nonatomic, retain) NSArray *tracks;
@property (nonatomic, retain) NSArray *albums;
@property (nonatomic, retain) NSArray *artists;
@property (nonatomic, retain) NSDictionary *trackByPath;
@property (nonatomic, readonly) BOOL scanning;
@property (nonatomic, readonly) int scanCount;
@property (nonatomic, readonly) int scanTotal;

+ (TPLibrary *)shared;
+ (NSArray *)scanRoots;
+ (BOOL)iTunesMusicEnabled;                 // also scan iTunes_Control/Music (default on)
+ (void)setITunesMusicEnabled:(BOOL)on;
+ (NSString *)supportDirectory;

- (void)start;          // load cache, then rescan in the background
- (void)rescan;         // rescan only
- (void)rebuildFromCacheOnly;
- (TPTrack *)trackForPath:(NSString *)path;
@end

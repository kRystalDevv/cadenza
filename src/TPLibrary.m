#import "TPLibrary.h"
#import "TPID3.h"
#import "TPTags.h"
#include <sys/stat.h>

NSString *const TPLibraryDidUpdateNotification = @"TPLibraryDidUpdate";
NSString *const TPLibraryScanProgressNotification = @"TPLibraryScanProgress";

BOOL TPIsSupportedExtension(NSString *ext) {
    ext = [ext lowercaseString];
    return [ext isEqualToString:@"mp3"] || [ext isEqualToString:@"opus"] || [ext isEqualToString:@"ogg"] ||
           [ext isEqualToString:@"flac"] || [ext isEqualToString:@"m4a"] || [ext isEqualToString:@"m4b"];
}

static NSInteger TPCompareTracksByTitle(id a, id b, void *ctx) {
    TPTrack *x = a, *y = b;
    NSComparisonResult r = [x.sortTitle compare:y.sortTitle];
    if (r == NSOrderedSame) r = [x.sortArtist compare:y.sortArtist];
    return r;
}

static NSInteger TPCompareTracksInAlbum(id a, id b, void *ctx) {
    TPTrack *x = a, *y = b;
    if (x.discNumber != y.discNumber) return x.discNumber < y.discNumber ? NSOrderedAscending : NSOrderedDescending;
    if (x.trackNumber != y.trackNumber) {
        // tracks without numbers go last
        if (x.trackNumber == 0) return NSOrderedDescending;
        if (y.trackNumber == 0) return NSOrderedAscending;
        return x.trackNumber < y.trackNumber ? NSOrderedAscending : NSOrderedDescending;
    }
    return [x.sortTitle compare:y.sortTitle];
}

static NSInteger TPCompareAlbums(id a, id b, void *ctx) {
    TPAlbum *x = a, *y = b;
    NSComparisonResult r = [x.sortTitle compare:y.sortTitle];
    if (r == NSOrderedSame) r = [TPSortKey(x.artist) compare:TPSortKey(y.artist)];
    return r;
}

static NSInteger TPCompareAlbumsByYear(id a, id b, void *ctx) {
    TPAlbum *x = a, *y = b;
    if (x.year != y.year) {
        if (x.year == 0) return NSOrderedDescending;
        if (y.year == 0) return NSOrderedAscending;
        return x.year < y.year ? NSOrderedAscending : NSOrderedDescending;
    }
    return [x.sortTitle compare:y.sortTitle];
}

static NSInteger TPCompareArtists(id a, id b, void *ctx) {
    return [((TPArtist *)a).sortName compare:((TPArtist *)b).sortName];
}

// Builds sorted indexes from a flat track array. Runs on the worker thread.
static NSDictionary *TPBuildIndexes(NSArray *input) {
    NSMutableArray *all = [NSMutableArray arrayWithArray:input];
    [all sortUsingFunction:TPCompareTracksByTitle context:NULL];

    NSMutableDictionary *albumByKey = [NSMutableDictionary dictionary];
    NSMutableArray *albums = [NSMutableArray array];
    for (TPTrack *t in all) {
        TPAlbum *al = [albumByKey objectForKey:t.albumKey];
        if (!al) {
            al = [[[TPAlbum alloc] init] autorelease];
            al.key = t.albumKey;
            al.title = t.album;
            al.sortTitle = TPSortKey(t.album);
            al.artist = [t.albumArtist length] ? t.albumArtist : t.artist;
            [albumByKey setObject:al forKey:t.albumKey];
            [albums addObject:al];
        } else if (![al.artist isEqualToString:t.artist] && ![t.albumArtist length]) {
            // several different artists on one album with no album artist -> compilation
            if (![al.artist isEqualToString:@"Various Artists"]) al.artist = @"Various Artists";
        }
        [al.tracks addObject:t];
        t.albumRef = al;
        if (t.year && (al.year == 0 || t.year < al.year)) al.year = t.year;
        al.duration += t.duration;
    }
    for (TPAlbum *al in albums) {
        [al.tracks sortUsingFunction:TPCompareTracksInAlbum context:NULL];
        al.sortArtist = TPSortKey(al.artist);
        al.searchKey = [[NSString stringWithFormat:@"%@ %@", al.title, al.artist] lowercaseString];
        double newest = 0;
        for (TPTrack *t in al.tracks) if (t.mtime > newest) newest = t.mtime;
        al.added = newest;
    }
    [albums sortUsingFunction:TPCompareAlbums context:NULL];

    NSMutableDictionary *artistByName = [NSMutableDictionary dictionary];
    NSMutableArray *artists = [NSMutableArray array];
    for (TPAlbum *al in albums) {
        NSString *nm = al.artist;
        NSString *k = [nm lowercaseString];
        TPArtist *ar = [artistByName objectForKey:k];
        if (!ar) {
            ar = [[[TPArtist alloc] init] autorelease];
            ar.name = nm;
            ar.sortName = TPSortKey(nm);
            [artistByName setObject:ar forKey:k];
            [artists addObject:ar];
        }
        [ar.albums addObject:al];
        ar.trackCount += (int)[al.tracks count];
    }
    for (TPArtist *ar in artists) [ar.albums sortUsingFunction:TPCompareAlbumsByYear context:NULL];
    [artists sortUsingFunction:TPCompareArtists context:NULL];

    NSMutableDictionary *byPath = [NSMutableDictionary dictionaryWithCapacity:[all count]];
    for (TPTrack *t in all) [byPath setObject:t forKey:t.path];

    return [NSDictionary dictionaryWithObjectsAndKeys:all, @"tracks", albums, @"albums", artists, @"artists", byPath, @"byPath", nil];
}

@implementation TPLibrary
@synthesize tracks, albums, artists, trackByPath, scanning, scanCount, scanTotal;

+ (TPLibrary *)shared {
    static TPLibrary *lib = nil;
    if (!lib) lib = [[TPLibrary alloc] init];
    return lib;
}

+ (NSString *)supportDirectory {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
    NSString *base = [dirs count] ? [dirs objectAtIndex:0] : NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"Tempo"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    return dir;
}

// Music synced from iTunes (the files have random names, the tags inside are what counts). On by default.
static NSString *const kTPITunesMusicDir = @"/var/mobile/Media/iTunes_Control/Music";

+ (BOOL)iTunesMusicEnabled {
    NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:@"TPScanITunes"];
    return n ? [n boolValue] : YES;
}

+ (void)setITunesMusicEnabled:(BOOL)on {
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"TPScanITunes"];
}

+ (NSArray *)scanRoots {
    NSMutableArray *roots = [NSMutableArray array];
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:@"TPScanRoots"];
    if ([custom count]) {
        [roots addObjectsFromArray:custom];
    } else {
        [roots addObject:@"/var/mobile/Media/Music"];
    }
    if ([TPLibrary iTunesMusicEnabled]) [roots addObject:kTPITunesMusicDir];
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if ([docs count] && ![roots containsObject:[docs objectAtIndex:0]]) [roots addObject:[docs objectAtIndex:0]];
    return roots;
}

- (id)init {
    if ((self = [super init])) {
        cachePath = [[[TPLibrary supportDirectory] stringByAppendingPathComponent:@"library.plist"] retain];
        tracks = [[NSArray alloc] init];
        albums = [[NSArray alloc] init];
        artists = [[NSArray alloc] init];
        trackByPath = [[NSDictionary alloc] init];
    }
    return self;
}

- (TPTrack *)trackForPath:(NSString *)path {
    return [trackByPath objectForKey:path];
}

#pragma mark - main-thread plumbing

- (void)applyIndexes:(NSDictionary *)idx {
    // Tracks that survive in the player queue but not in the new index would keep a
    // dangling (unretained) album pointer, so clear it.
    NSDictionary *newByPath = [idx objectForKey:@"byPath"];
    for (TPTrack *t in self.tracks) {
        if ([newByPath objectForKey:t.path] != t) t.albumRef = nil;
    }
    self.tracks = [idx objectForKey:@"tracks"];
    self.albums = [idx objectForKey:@"albums"];
    self.artists = [idx objectForKey:@"artists"];
    self.trackByPath = [idx objectForKey:@"byPath"];
    [[NSNotificationCenter defaultCenter] postNotificationName:TPLibraryDidUpdateNotification object:self];
}

- (void)progress:(NSDictionary *)d {
    scanCount = [[d objectForKey:@"count"] intValue];
    scanTotal = [[d objectForKey:@"total"] intValue];
    if ([[d objectForKey:@"done"] boolValue]) scanning = NO;
    [[NSNotificationCenter defaultCenter] postNotificationName:TPLibraryScanProgressNotification object:self userInfo:d];
    if (!scanning && rescanPending) {
        rescanPending = NO;
        [self rescan];
    }
}

#pragma mark - worker

- (void)start {
    [self launchWorkerScan:YES];
}

- (void)rescan {
    if (scanning) { rescanPending = YES; return; }
    [self launchWorkerScan:NO];
}

- (void)rebuildFromCacheOnly {
    [self launchWorkerScan:YES];
}

- (void)launchWorkerScan:(BOOL)loadCacheFirst {
    if (scanning) return;
    scanning = YES;
    scanCount = 0;
    scanTotal = 0;
    [NSThread detachNewThreadSelector:@selector(workerMain:) toTarget:self
                           withObject:[NSNumber numberWithBool:loadCacheFirst]];
}

- (NSMutableDictionary *)loadCachedTracks {
    NSMutableDictionary *byPath = [NSMutableDictionary dictionary];
    NSData *d = [NSData dataWithContentsOfFile:cachePath];
    if (!d) return byPath;
    NSArray *arr = [NSPropertyListSerialization propertyListFromData:d
                                                    mutabilityOption:NSPropertyListImmutable
                                                              format:NULL errorDescription:NULL];
    if (![arr isKindOfClass:[NSArray class]]) return byPath;
    for (NSDictionary *e in arr) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        TPTrack *t = [TPTrack trackFromPlist:e];
        if (t) [byPath setObject:t forKey:t.path];
    }
    return byPath;
}

- (void)saveCache:(NSArray *)all {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:[all count]];
    for (TPTrack *t in all) [arr addObject:[t plistRepresentation]];
    NSData *d = [NSPropertyListSerialization dataFromPropertyList:arr
                                                           format:NSPropertyListBinaryFormat_v1_0
                                                 errorDescription:NULL];
    [d writeToFile:cachePath atomically:YES];
}

// Recursive directory walk without NSDirectoryEnumerator overhead surprises.
- (void)collectFilesIn:(NSString *)dir into:(NSMutableArray *)out depth:(int)depth {
    if (depth > 12) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat([full fileSystemRepresentation], &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            [self collectFilesIn:full into:out depth:depth + 1];
        } else if (S_ISREG(st.st_mode) && TPIsSupportedExtension([name pathExtension])) {
            [out addObject:full];
        }
    }
}

- (void)workerMain:(NSNumber *)loadCacheFirst {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    [NSThread setThreadPriority:0.25];

    NSMutableDictionary *cached = [self loadCachedTracks];
    if ([loadCacheFirst boolValue] && [cached count]) {
        NSDictionary *idx = TPBuildIndexes([cached allValues]);
        [self performSelectorOnMainThread:@selector(applyIndexes:) withObject:idx waitUntilDone:NO];
    } else if (![loadCacheFirst boolValue]) {
        // explicit rescan: keep what we have showing, only reuse cached tags
    }

    // 1. find files
    NSMutableArray *files = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *root in [TPLibrary scanRoots]) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:root isDirectory:&isDir]) {
            if ([root isEqualToString:@"/var/mobile/Media/Music"])
                [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];
            continue;
        }
        if (isDir) [self collectFilesIn:root into:files depth:0];
    }

    int total = (int)[files count];
    {
        NSDictionary *p0 = [NSDictionary dictionaryWithObjectsAndKeys:
                            [NSNumber numberWithInt:0], @"count", [NSNumber numberWithInt:total], @"total",
                            [NSNumber numberWithBool:NO], @"done", nil];
        [self performSelectorOnMainThread:@selector(progress:) withObject:p0 waitUntilDone:NO];
    }

    // 2. read tags (only for new / changed files)
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:[files count]];
    int count = 0;
    BOOL changed = ([files count] != [cached count]);
    NSAutoreleasePool *inner = [[NSAutoreleasePool alloc] init];
    for (NSString *path in files) {
        struct stat st;
        if (stat([path fileSystemRepresentation], &st) != 0) continue;
        TPTrack *t = [cached objectForKey:path];
        if (t && t.fileSize == (unsigned long long)st.st_size && fabs(t.mtime - (double)st.st_mtime) < 1.0) {
            [result addObject:t];
        } else {
            changed = YES;
            TPTrack *nt = [[[TPTrack alloc] init] autorelease];
            nt.path = path;
            nt.fileSize = (unsigned long long)st.st_size;
            nt.mtime = (double)st.st_mtime;
            TPID3Info *info = TPReadTagsForPath(path, nt.fileSize);
            if (!info) continue;        // unreadable, or an .ogg that is not Opus
            {
                nt.title = info.title;
                nt.artist = info.artist;
                nt.albumArtist = info.albumArtist;
                nt.album = info.album;
                nt.trackNumber = info.trackNumber;
                nt.discNumber = info.discNumber;
                nt.year = info.year;
                nt.duration = info.duration;
                nt.hasArtwork = info.hasArtwork;
            }
            [nt finalizeTags];
            [result addObject:nt];
        }
        count++;
        if ((count % 25) == 0) {
            NSDictionary *p = [NSDictionary dictionaryWithObjectsAndKeys:
                               [NSNumber numberWithInt:count], @"count",
                               [NSNumber numberWithInt:total], @"total",
                               [NSNumber numberWithBool:NO], @"done", nil];
            [self performSelectorOnMainThread:@selector(progress:) withObject:p waitUntilDone:NO];
            [inner drain];
            inner = [[NSAutoreleasePool alloc] init];
        }
    }
    [inner drain];

    // 3. publish
    if (changed || ![loadCacheFirst boolValue] || [self.tracks count] == 0) {
        NSDictionary *idx = TPBuildIndexes(result);
        [self performSelectorOnMainThread:@selector(applyIndexes:) withObject:idx waitUntilDone:NO];
        if (changed) [self saveCache:[idx objectForKey:@"tracks"]];
    }
    NSDictionary *p = [NSDictionary dictionaryWithObjectsAndKeys:
                       [NSNumber numberWithInt:count], @"count",
                       [NSNumber numberWithInt:total], @"total",
                       [NSNumber numberWithBool:YES], @"done", nil];
    [self performSelectorOnMainThread:@selector(progress:) withObject:p waitUntilDone:NO];
    [pool drain];
}
@end

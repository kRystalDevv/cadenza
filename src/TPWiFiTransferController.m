#import "TPWiFiTransferController.h"
#import "TPLibrary.h"
#import "TPTheme.h"
#import "TPViews.h"
#import "GCDWebServer.h"
#import "GCDWebServerConnection.h"
#import "GCDWebServerDataResponse.h"
#import "GCDWebServerFileRequest.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <net/if.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const NSUInteger TPMaxUploadSize = 1024UL * 1024UL * 1024UL;

@interface TPTransferServer : GCDWebServer
@property (atomic) BOOL active;
@property (nonatomic) BOOL receiving;
@property (nonatomic) in_addr_t address;
@property (nonatomic) in_addr_t netmask;
@property (nonatomic) int musicFD;
@property (nonatomic, copy) NSString *password;
@end

@implementation TPTransferServer
- (void)dealloc { close(_musicFD); }
@end

@interface TPTransferConnection : GCDWebServerConnection
@end

@implementation TPTransferConnection
- (BOOL)open {
    TPTransferServer *server = (TPTransferServer *)self.server;
    if (!server.active || self.isUsingIPv6) return NO;
    NSData *localData = self.localAddressData, *remoteData = self.remoteAddressData;
    if (localData.length < sizeof(struct sockaddr_in) || remoteData.length < sizeof(struct sockaddr_in)) return NO;
    const struct sockaddr_in *local = localData.bytes, *remote = remoteData.bytes;
    return local->sin_addr.s_addr == server.address &&
           (remote->sin_addr.s_addr & server.netmask) == (server.address & server.netmask) &&
           [super open];
}
@end

@interface TPTransferRequest : GCDWebServerFileRequest
@property (nonatomic, strong) TPTransferServer *session;
@property (nonatomic, copy) NSString *filename;
- (void)finish;
@end

@implementation TPTransferRequest
- (BOOL)writeData:(NSData *)data error:(NSError **)error {
    if (!self.session.active) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ECANCELED userInfo:nil];
        return NO;
    }
    return [super writeData:data error:error];
}

- (void)finish {
    TPTransferServer *session = self.session;
    self.session = nil;
    @synchronized (session) { session.receiving = NO; }
}

- (void)dealloc { [self finish]; }
@end

static BOOL TPWiFiAddress(in_addr_t *address, in_addr_t *netmask) {
    struct ifaddrs *interfaces;
    if (getifaddrs(&interfaces) != 0) return NO;
    BOOL found = NO;
    for (struct ifaddrs *it = interfaces; it; it = it->ifa_next) {
        if (strcmp(it->ifa_name, "en0") || !(it->ifa_flags & IFF_UP) ||
            !it->ifa_addr || it->ifa_addr->sa_family != AF_INET || !it->ifa_netmask) continue;
        *address = ((struct sockaddr_in *)it->ifa_addr)->sin_addr.s_addr;
        *netmask = ((struct sockaddr_in *)it->ifa_netmask)->sin_addr.s_addr;
        found = *address != 0 && *netmask != 0;
        if (found) break;
    }
    freeifaddrs(interfaces);
    return found;
}

static int TPOpenMusicDirectory(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!documents) return -1;
    int root = open(documents.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (root < 0) return -1;
    int music = -1;
    if (mkdirat(root, "Music", 0700) == 0 || errno == EEXIST)
        music = openat(root, "Music", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(root);
    return music;
}

static NSString *TPHeader(NSDictionary *headers, NSString *field) {
    for (NSString *key in headers)
        if ([key caseInsensitiveCompare:field] == NSOrderedSame) return headers[key];
    return nil;
}

static NSString *TPUploadFilename(NSString *encoded) {
    NSString *name = [[encoded stringByRemovingPercentEncoding] precomposedStringWithCanonicalMapping];
    if (!name.length || [name hasPrefix:@"."] ||
        [name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > NAME_MAX ||
        [name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:"]].location != NSNotFound ||
        [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        !TPIsSupportedExtension(name.pathExtension)) return nil;
    return name;
}

static BOOL TPFilesMatch(int source, int candidate, off_t size) {
    struct stat st;
    if (fstat(candidate, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size != size) return NO;
    unsigned char a[16384], b[16384];
    for (off_t offset = 0; offset < size;) {
        size_t count = (size_t)MIN((off_t)sizeof(a), size - offset);
        ssize_t n = pread(source, a, count, offset);
        if (n <= 0 || pread(candidate, b, (size_t)n, offset) != n || memcmp(a, b, (size_t)n) != 0) return NO;
        offset += n;
    }
    return YES;
}

static BOOL TPHasDuplicate(TPTransferServer *server, int source, off_t size) {
    int listing = openat(server.musicFD, ".", O_RDONLY | O_DIRECTORY);
    if (listing < 0) return NO;
    DIR *entries = fdopendir(listing);
    if (!entries) { close(listing); return NO; }
    BOOL duplicate = NO;
    struct dirent *entry;
    while (server.active && (entry = readdir(entries))) {
        if (entry->d_name[0] == '.') continue;
        struct stat st;
        if (fstatat(server.musicFD, entry->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0 ||
            !S_ISREG(st.st_mode) || st.st_size != size) continue;
        int candidate = openat(server.musicFD, entry->d_name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (candidate < 0) continue;
        duplicate = TPFilesMatch(source, candidate, size);
        close(candidate);
        if (duplicate) break;
    }
    closedir(entries);
    return duplicate;
}

static GCDWebServerResponse *TPResponse(NSInteger status, NSString *message) {
    GCDWebServerResponse *response = message ? [GCDWebServerDataResponse responseWithText:message] :
                                              [GCDWebServerResponse responseWithStatusCode:status];
    response.statusCode = status;
    return response;
}

static GCDWebServerResponse *TPReceiveMusic(TPTransferRequest *request) {
    TPTransferServer *server = request.session;
    const char *temp = request.temporaryPath.fileSystemRepresentation;
    int source = open(temp, O_RDONLY | O_NOFOLLOW);
    if (source < 0) return TPResponse(500, @"Could not read the upload.");
    struct stat st;
    BOOL complete = fstat(source, &st) == 0 && S_ISREG(st.st_mode) &&
                    st.st_size == (off_t)request.contentLength;
    BOOL duplicate = complete && TPHasDuplicate(server, source, st.st_size);
    close(source);
    if (!complete) return TPResponse(400, @"Upload interrupted.");
    @synchronized (server) {
        if (!server.active) return TPResponse(503, @"Start a new session in Cadenza.");
        if (duplicate) return TPResponse(409, @"Already in the Music folder.");
        if (linkat(AT_FDCWD, temp, server.musicFD, request.filename.fileSystemRepresentation, 0) != 0)
            return errno == EEXIST ? TPResponse(409, @"A file with this name already exists.") :
                                    TPResponse(507, @"Could not save the file. Check available storage.");
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        TPLibrary *library = [TPLibrary shared];
        [NSObject cancelPreviousPerformRequestsWithTarget:library selector:@selector(rescan) object:nil];
        [library performSelector:@selector(rescan) withObject:nil afterDelay:0.6];
    });
    return TPResponse(201, @"Added");
}

static void TPAddTransferHandlers(TPTransferServer *server, NSString *address) {
    __weak TPTransferServer *weakServer = server;
    [server addHandlerWithMatchBlock:^GCDWebServerRequest *(NSString *method, NSURL *url, NSDictionary *headers,
                                                           NSString *path, NSDictionary *query) {
        TPTransferServer *session = weakServer;
        if (!session.active) return nil;
        NSString *host = [NSString stringWithFormat:@"%@:%lu", address, (unsigned long)session.port];
        if (![TPHeader(headers, @"Host") isEqualToString:host]) return nil;
        NSString *origin = TPHeader(headers, @"Origin");
        if (origin && ![origin isEqualToString:[@"http://" stringByAppendingString:host]]) return nil;
        if (TPHeader(headers, @"Transfer-Encoding") || TPHeader(headers, @"Content-Encoding")) return nil;

        BOOL upload = [method isEqualToString:@"POST"] && [path isEqualToString:@"/upload"];
        Class requestClass = upload ? TPTransferRequest.class : GCDWebServerRequest.class;
        GCDWebServerRequest *request = [[requestClass alloc] initWithMethod:method url:url headers:headers path:path query:query];
        NSString *length = TPHeader(headers, @"Content-Length");
        if (!upload) return !length || [length isEqualToString:@"0"] ? request : nil;

        if (![TPHeader(headers, @"X-Cadenza-Password") isEqualToString:session.password] ||
            !length.length || length.length > 10 ||
            [length rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location != NSNotFound ||
            !request.contentLength || request.contentLength > TPMaxUploadSize) return nil;
        NSString *name = TPUploadFilename(TPHeader(headers, @"X-Cadenza-Name"));
        if (!name) return nil;
        @synchronized (session) {
            if (!session.active || session.receiving) return nil;
            session.receiving = YES;
            ((TPTransferRequest *)request).session = session;
            ((TPTransferRequest *)request).filename = name;
        }
        return request;
    } processBlock:^GCDWebServerResponse *(GCDWebServerRequest *request) {
        if ([request isKindOfClass:TPTransferRequest.class]) {
            TPTransferRequest *upload = (TPTransferRequest *)request;
            GCDWebServerResponse *response = TPReceiveMusic(upload);
            [upload finish];
            return response;
        }
        TPTransferServer *session = weakServer;
        if (!session.active) return TPResponse(503, @"Start a new session in Cadenza.");
        if ([request.method isEqualToString:@"POST"] && [request.path isEqualToString:@"/session"])
            return [TPHeader(request.headers, @"X-Cadenza-Password") isEqualToString:session.password] ?
                TPResponse(204, nil) : TPResponse(401, @"Check the session password in Cadenza.");

        BOOL page = [request.path isEqualToString:@"/"];
        if (![request.method isEqualToString:@"GET"] || (!page && ![request.path isEqualToString:@"/transfer.js"]))
            return TPResponse(404, nil);
        NSString *resource = [[NSBundle mainBundle] pathForResource:@"WiFiTransfer" ofType:page ? @"html" : @"js"];
        NSData *data = resource ? [NSData dataWithContentsOfFile:resource] : nil;
        if (!data) return TPResponse(500, nil);
        GCDWebServerResponse *response = [GCDWebServerDataResponse responseWithData:data
            contentType:page ? @"text/html; charset=utf-8" : @"application/javascript; charset=utf-8"];
        [response setValue:@"default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
       forAdditionalHeader:@"Content-Security-Policy"];
        [response setValue:@"nosniff" forAdditionalHeader:@"X-Content-Type-Options"];
        [response setValue:@"no-referrer" forAdditionalHeader:@"Referrer-Policy"];
        return response;
    }];
}

@implementation TPWiFiTransferController {
    TPTransferServer *_server;
    UILabel *_details;
    UIButton *_toggle;
    BOOL _restoreIdleTimer;
}

- (void)loadView {
    UIView *view = [[UIView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = [TPTheme background];
    self.view = view;

    TPTopBar *bar = [[TPTopBar alloc] initWithWidth:view.bounds.size.width backTitle:@"Settings"];
    bar.titleLabel.text = @"Wi-Fi Transfer";
    [bar.backButton addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [view addSubview:bar];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.indicatorStyle = [TPTheme indicatorStyle];
    [view addSubview:scroll];

    _details = [[UILabel alloc] initWithFrame:CGRectZero];
    _details.numberOfLines = 0;
    _details.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _details.adjustsFontForContentSizeCategory = YES;
    _details.textColor = [TPTheme textPrimary];

    _toggle = [UIButton buttonWithType:UIButtonTypeSystem];
    _toggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    _toggle.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    _toggle.titleLabel.adjustsFontForContentSizeCategory = YES;
    _toggle.titleLabel.numberOfLines = 0;
    _toggle.tintColor = [TPTheme accent];
    [_toggle addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_details, _toggle]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:view.topAnchor constant:44],
        [scroll.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32],
        [_toggle.heightAnchor constraintGreaterThanOrEqualToConstant:44]
    ]];
    [self stop];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(stopForBackground:)
                                                 name:UIApplicationDidEnterBackgroundNotification object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self endSession];
}

- (void)back {
    [self stop];
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)stopForBackground:(NSNotification *)notification { [self stop]; }

- (void)endSession {
    TPTransferServer *server = _server;
    if (!server) return;
    @synchronized (server) { server.active = NO; }
    [server stop];
    _server = nil;
    [UIApplication sharedApplication].idleTimerDisabled = _restoreIdleTimer;
}

- (void)stop {
    [self endSession];
    _details.text = @"Open the transfer page in a browser on the same Wi-Fi network. Keep Cadenza open during uploads.";
    [_toggle setTitle:@"Start Transfer" forState:UIControlStateNormal];
}

- (void)toggle {
    if (_server) { [self stop]; return; }
    in_addr_t address, mask;
    if (!TPWiFiAddress(&address, &mask)) {
        _details.text = @"Connect to Wi-Fi and tap Start Transfer again.";
        return;
    }
    int music = TPOpenMusicDirectory();
    if (music < 0) {
        _details.text = @"Cadenza couldn’t open its Documents/Music folder.";
        return;
    }
    TPTransferServer *server = [[TPTransferServer alloc] init];
    server.musicFD = music;
    server.address = address;
    server.netmask = mask;
    server.password = [NSString stringWithFormat:@"%08X%04X", arc4random(), arc4random_uniform(65536)];
    struct in_addr ip = { .s_addr = address };
    char ipBuffer[INET_ADDRSTRLEN];
    inet_ntop(AF_INET, &ip, ipBuffer, sizeof(ipBuffer));
    NSString *host = [NSString stringWithUTF8String:ipBuffer];
    TPAddTransferHandlers(server, host);
    NSError *error = nil;
    server.active = YES;
    if (![server startWithOptions:@{GCDWebServerOption_ConnectionClass:TPTransferConnection.class,
                                    GCDWebServerOption_AutomaticallySuspendInBackground:@NO}
                            error:&error]) {
        _details.text = @"Cadenza couldn’t start the transfer. Check Local Network access in iOS Settings and try again.";
        return;
    }
    _server = server;
    _restoreIdleTimer = [UIApplication sharedApplication].idleTimerDisabled;
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    _details.text = [NSString stringWithFormat:@"Local URL\nhttp://%@:%lu/\n\nSession password\n%@\n\nKeep Cadenza open and use a browser on the same Wi-Fi.",
                     host, (unsigned long)server.port, server.password];
    [_toggle setTitle:@"Stop Transfer" forState:UIControlStateNormal];
}
@end

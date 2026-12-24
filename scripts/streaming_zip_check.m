// Feeds an .ipa to Apple's own streaming extractor, the code that receives an
// app on iOS (StreamingZip.framework, private, also part of macOS).
//
// usage: streaming_zip_check <ipa> <output folder> <stream|passthrough>
//
// "stream": the app is extracted while the bytes arrive. "passthrough": the
// extractor does not recognise the archive and only copies it to disk, to be
// extracted afterwards.

#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/runtime.h>

@interface NSObject (StreamingZip)
- (id)initForLocalExtractionWithPath:(NSString *)path options:(NSDictionary *)options resumptionOffset:(unsigned long long *)offset;
- (void)setDelegate:(id)delegate;
- (void)supplyBytes:(NSData *)bytes withCompletionBlock:(void (^)(uintptr_t, uintptr_t))block;
- (void)finishStreamWithCompletionBlock:(void (^)(uintptr_t, uintptr_t))block;
@end

@interface Delegate : NSObject
@property (atomic) BOOL passedThrough;
@property (atomic, copy) NSString *archivePath;
@property (atomic) double progress;
@end

@implementation Delegate
- (void)setExtractionProgress:(double)progress { self.progress = progress; }
- (void)extractionEnteredPassThroughMode { self.passedThrough = YES; }
- (void)extractionCompleteAtArchivePath:(NSString *)path { self.archivePath = path; }
@end

static void dumpMethods(Class class) {
	unsigned count = 0;
	Method *methods = class_copyMethodList(class, &count);
	for (unsigned i = 0; i < count; i++) {
		printf("  - %s  %s\n", sel_getName(method_getName(methods[i])), method_getTypeEncoding(methods[i]));
	}
	free(methods);
}

// The first argument of both completion blocks is an NSError, or nil.
static int failed(const char *step, uintptr_t first) {
	if (first < 0x10000) return 0;
	printf("%s: %s\n", step, [[(__bridge id)(void *)first description] UTF8String]);
	return 1;
}

int main(int argc, char **argv) {
	@autoreleasepool {
		if (argc != 4) return 64;
		NSString *output = @(argv[2]);
		BOOL expectsStream = strcmp(argv[3], "stream") == 0;
		dlopen("/System/Library/PrivateFrameworks/StreamingZip.framework/StreamingZip", RTLD_NOW);
		Class class = NSClassFromString(@"SZExtractor");
		if (!class) {
			// Not on this macOS: nothing to check against.
			printf("StreamingZip is not available here, skipped.\n");
			return 0;
		}
		for (NSString *name in @[@"initForLocalExtractionWithPath:options:resumptionOffset:", @"setDelegate:", @"supplyBytes:withCompletionBlock:", @"finishStreamWithCompletionBlock:"]) {
			if (![class instancesRespondToSelector:NSSelectorFromString(name)]) {
				printf("SZExtractor has no %s:\n", name.UTF8String);
				dumpMethods(class);
				return 1;
			}
		}

		[NSFileManager.defaultManager createDirectoryAtPath:output withIntermediateDirectories:YES attributes:nil error:nil];
		NSFileHandle *archive = [NSFileHandle fileHandleForReadingAtPath:@(argv[1])];
		Delegate *delegate = [Delegate new];
		unsigned long long offset = 0;
		id extractor = [[class alloc] initForLocalExtractionWithPath:output options:nil resumptionOffset:&offset];
		if (!extractor) { printf("SZExtractor was not created\n"); return 1; }
		[extractor setDelegate:delegate];

		NSDate *start = [NSDate date];
		unsigned long long sent = 0;
		__block int errors = 0;
		dispatch_semaphore_t done = dispatch_semaphore_create(0);
		while (!errors) {
			@autoreleasepool {
				NSData *chunk = [archive readDataUpToLength:1 << 20 error:nil];
				if (chunk.length == 0) break;
				[extractor supplyBytes:chunk withCompletionBlock:^(uintptr_t first, uintptr_t second) {
					errors += failed("supplyBytes", first);
					dispatch_semaphore_signal(done);
				}];
				if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC))) {
					printf("supplyBytes: no answer after 30 s\n");
					return 1;
				}
				sent += chunk.length;
			}
		}
		if (!errors) {
			[extractor finishStreamWithCompletionBlock:^(uintptr_t first, uintptr_t second) {
				errors += failed("finishStream", first);
				dispatch_semaphore_signal(done);
			}];
			if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC))) {
				printf("finishStream: no answer after 60 s\n");
				return 1;
			}
		}
		double seconds = -start.timeIntervalSinceNow;
		[NSThread sleepForTimeInterval:0.2]; // delegate calls are asynchronous
		printf("%s: %s, %.0f MB in %.2f s, progress %.2f%s%s\n", [@(argv[1]) lastPathComponent].UTF8String,
			delegate.passedThrough ? "passed through (extraction still to do)" : "extracted while received",
			sent / 1e6, seconds, delegate.progress,
			delegate.archivePath ? ", left at " : "", delegate.archivePath ? delegate.archivePath.UTF8String : "");
		if (errors) return 1;
		if (delegate.passedThrough == expectsStream) {
			printf("expected %s\n", argv[3]);
			return 1;
		}
		return 0;
	}
}

// Loaded into FreeRDP's SDL client (DYLD_INSERT_LIBRARIES) to give every
// Windows app its own Dock icon.
//
// One FreeRDP process owns all windows, and macOS gives a process one Dock
// icon. So FreeRDP itself stays out of the Dock, and each Windows app gets a
// small Mac app (its launcher) that stays open while the app has windows. This
// file tells those launchers which windows exist, and raises or closes an app's
// windows when its launcher asks.
//
// Windows reports the program behind each window id. FreeRDP keeps the link
// from window id to Mac window private, so windows are matched by title when
// they are created, and the match is kept from then on.

#import <AppKit/AppKit.h>
#include <SDL3/SDL.h>
#include <freerdp/freerdp.h>
#include <freerdp/client/rail.h>
#include <freerdp/event.h>
#include <freerdp/window.h>
#include <winpr/collections.h>

static NSString* const kState = @"com.macwinboat.dock.state";
static NSString* const kQuery = @"com.macwinboat.dock.query";
static NSString* const kRaise = @"com.macwinboat.dock.raise";
static NSString* const kClose = @"com.macwinboat.dock.close";
/// Not declared by older FreeRDP headers under one stable name.
static const UINT32 kExtendedAppIdSupported = 0x100;

@interface MWBWindow : NSObject
@property(nonatomic) SDL_WindowID sdlId;
@property(nonatomic, weak) NSWindow* window;
@property(nonatomic) uint32_t remoteId; // 0 until matched
@property(nonatomic, copy) NSString* iconFile;
@end
@implementation MWBWindow
@end

// Everything below is only touched on the main thread.
static NSMutableDictionary<NSNumber*, MWBWindow*>* windows;   // SDL id -> window
static NSMutableDictionary<NSNumber*, NSString*>* titles;     // remote id -> title
static NSMutableDictionary<NSNumber*, NSString*>* programs;   // remote id -> exe path
static NSMutableDictionary<NSString*, NSDate*>* launched;     // program -> when its Dock app was started
static BOOL updateQueued;

static void onMain(dispatch_block_t block)
{
	if (NSThread.isMainThread)
		block();
	else
		dispatch_async(dispatch_get_main_queue(), block);
}

// MARK: - State

static NSString* programOf(MWBWindow* w)
{
	return w.remoteId ? programs[@(w.remoteId)] : nil;
}

/// Parts of Windows itself that never deserve a Dock icon.
static BOOL isSystemPart(NSString* program)
{
	static NSSet* names;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		names = [NSSet setWithArray:@[ @"rdpinit.exe", @"rdpshell.exe", @"shellexperiencehost.exe",
			                           @"startmenuexperiencehost.exe", @"searchhost.exe", @"logonui.exe",
			                           @"consent.exe", @"lockapp.exe", @"textinputhost.exe" ]];
	});
	NSString* name = [program componentsSeparatedByString:@"\\"].lastObject;
	return [names containsObject:name];
}

static BOOL isOpen(NSWindow* w)
{
	return w && (w.isVisible || w.isMiniaturized);
}

static void matchWindows(void)
{
	NSMutableSet* taken = [NSMutableSet set];
	for (MWBWindow* w in windows.allValues)
		if (w.remoteId)
			[taken addObject:@(w.remoteId)];
	for (MWBWindow* w in windows.allValues)
	{
		NSString* title = w.window.title;
		if (w.remoteId || title.length == 0)
			continue;
		for (NSNumber* remote in [titles.allKeys sortedArrayUsingSelector:@selector(compare:)])
		{
			if ([taken containsObject:remote] || ![titles[remote] isEqualToString:title])
				continue;
			w.remoteId = remote.unsignedIntValue;
			[taken addObject:remote];
			break;
		}
	}

	// Some packaged apps, such as Windows Security, never send a title. Pair an
	// untitled window with such an app, but only if there is just one of each.
	NSMutableArray<MWBWindow*>* untitled = [NSMutableArray array];
	for (MWBWindow* w in windows.allValues)
		if (!w.remoteId && isOpen(w.window) && w.window.title.length == 0 && w.window.frame.size.width >= 200 &&
		    w.window.frame.size.height >= 200)
			[untitled addObject:w];
	NSMutableArray<NSNumber*>* nameless = [NSMutableArray array];
	for (NSNumber* remote in programs)
		if (![taken containsObject:remote] && titles[remote].length == 0 && [programs[remote] containsString:@"!"])
			[nameless addObject:remote];
	if (untitled.count == 1 && nameless.count == 1)
		untitled[0].remoteId = nameless[0].unsignedIntValue;
}

static NSDictionary<NSString*, NSNumber*>* openApps(void)
{
	NSMutableDictionary* apps = [NSMutableDictionary dictionary];
	for (MWBWindow* w in windows.allValues)
	{
		NSString* program = programOf(w);
		if (program && isOpen(w.window) && !isSystemPart(program))
			apps[program] = @([apps[program] intValue] + 1);
	}
	return apps;
}

/// The Dock app for a program: a launcher, or one made earlier for a program
/// that isn't in the Start Menu. Several launchers can start the same program
/// with different arguments; one that is running wins, then one without any.
static NSURL* dockAppFor(NSString* program, BOOL* running)
{
	NSURL* best = nil;
	int bestScore = 0;
	const char* dirs = getenv("MWB_DOCK_DIRS");
	for (NSString* dir in [@(dirs ?: "") componentsSeparatedByString:@":"])
	{
		NSArray* names = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]
		    sortedArrayUsingComparator:^(NSString* a, NSString* b) {
			    return a.length == b.length ? [a compare:b] : a.length < b.length ? NSOrderedAscending : NSOrderedDescending;
		    }];
		for (NSString* name in names)
		{
			NSURL* url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
			// Read the file: NSBundle would keep serving a cached copy.
			NSDictionary* info = [NSDictionary
			    dictionaryWithContentsOfURL:[url URLByAppendingPathComponent:@"Contents/Info.plist"]
			                          error:nil];
			NSString* own = info[@"MWBAppID"] ?: info[@"MWBProgram"];
			if (![own isKindOfClass:NSString.class] || ![own.lowercaseString isEqualToString:program])
				continue;
			BOOL isRunning = [NSRunningApplication
			                     runningApplicationsWithBundleIdentifier:info[@"CFBundleIdentifier"] ?: @""]
			                     .count > 0;
			int score = isRunning ? 3 : info[@"MWBArguments"] ? 1 : 2;
			if (score > bestScore)
			{
				best = url;
				bestScore = score;
			}
		}
	}
	*running = bestScore == 3;
	return best;
}

static void startDockApp(NSString* program)
{
	BOOL running = NO;
	NSURL* app = dockAppFor(program, &running);
	if (running || (launched[program] && -launched[program].timeIntervalSinceNow < 10))
		return;
	launched[program] = NSDate.date;

	if (app)
	{
		NSWorkspaceOpenConfiguration* config = [NSWorkspaceOpenConfiguration configuration];
		config.arguments = @[ @"--attach" ];
		config.activates = NO;
		config.addsToRecentItems = NO;
		[NSWorkspace.sharedWorkspace openApplicationAtURL:app configuration:config completionHandler:nil];
		return;
	}
	// Not in the Start Menu: have macWinBoat make a Dock app for it.
	const char* helper = getenv("MWB_HELPER");
	if (!helper)
		return;
	NSMutableArray* arguments = [@[ @"dock-app", program ] mutableCopy];
	for (MWBWindow* w in windows.allValues)
		if (w.iconFile && [programOf(w) isEqualToString:program])
		{
			[arguments addObjectsFromArray:@[ @"--icon", w.iconFile ]];
			break;
		}
	NSTask* task = [[NSTask alloc] init];
	task.executableURL = [NSURL fileURLWithPath:@(helper)];
	task.arguments = arguments;
	[task launchAndReturnError:nil];
}

static void post(void)
{
	[NSDistributedNotificationCenter.defaultCenter
	    postNotificationName:kState
	                  object:nil
	                userInfo:@{ @"pid" : @(getpid()), @"apps" : openApps() }
	      deliverImmediately:YES];
}

static void update(void)
{
	if (updateQueued)
		return;
	updateQueued = YES;
	// Windows come and go in bursts, and scripts flash a window while starting.
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
		updateQueued = NO;
		matchWindows();
		for (NSString* program in openApps())
			startDockApp(program);
		post();
	});
}

// MARK: - Requests from the Dock apps

@interface MWBRequests : NSObject
@end
@implementation MWBRequests

- (NSArray<MWBWindow*>*)windowsFor:(NSNotification*)note
{
	NSString* program = note.userInfo[@"program"];
	return [windows.allValues filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(MWBWindow* w, id _) {
		return isOpen(w.window) && [programOf(w) isEqual:program];
	}]];
}

- (void)query:(NSNotification*)note
{
	post();
}

- (void)raise:(NSNotification*)note
{
	NSArray<MWBWindow*>* mine = [self windowsFor:note];
	NSMutableArray<NSWindow*>* visible = [NSMutableArray array];
	// Front to back, so that the order among them stays as it was.
	for (NSWindow* w in NSApp.orderedWindows)
		for (MWBWindow* m in mine)
			if (m.window == w && w.isVisible && !w.isMiniaturized)
				[visible addObject:w];
	[NSApp activateIgnoringOtherApps:YES];
	if (visible.count == 0)
	{
		[mine.firstObject.window deminiaturize:nil];
		[mine.firstObject.window makeKeyAndOrderFront:nil];
		return;
	}
	for (NSWindow* w in visible.reverseObjectEnumerator)
		[w orderFront:nil];
	[visible.firstObject makeKeyAndOrderFront:nil];
}

/// Asks Windows to close them, so apps can still offer to save.
- (void)close:(NSNotification*)note
{
	for (MWBWindow* w in [self windowsFor:note])
	{
		SDL_Event event = { 0 };
		event.window.type = SDL_EVENT_WINDOW_CLOSE_REQUESTED;
		event.window.windowID = w.sdlId;
		SDL_PushEvent(&event);
	}
}

/// Cmd-Q means "quit this app", not "disconnect every Windows app".
- (void)quitFrontApp:(id)sender
{
	for (MWBWindow* w in windows.allValues)
		if (w.window == NSApp.keyWindow && programOf(w))
		{
			[self close:[NSNotification notificationWithName:kClose
			                                          object:nil
			                                        userInfo:@{ @"program" : programOf(w) }]];
			return;
		}
}
@end

static MWBRequests* requests;

static void retargetQuit(NSMenu* menu)
{
	for (NSMenuItem* item in menu.itemArray)
	{
		if (item.action == @selector(terminate:))
		{
			item.target = requests;
			item.action = @selector(quitFrontApp:);
		}
		if (item.submenu)
			retargetQuit(item.submenu);
	}
}

// MARK: - Hooks into FreeRDP's remote app channel

static pcRailServerGetAppIdResponse nextAppId;
static pcRailClientInformation nextInformation;
static pWindowCreate nextCreate, nextUpdate;
static pWindowDelete nextDelete;

static void noteTitle(const WINDOW_ORDER_INFO* order, const WINDOW_STATE_ORDER* state)
{
	if (!(order->fieldFlags & WINDOW_ORDER_FIELD_TITLE) || !state->titleInfo.string)
		return;
	NSString* title = [[NSString alloc] initWithBytes:state->titleInfo.string
	                                           length:state->titleInfo.length
	                                         encoding:NSUTF16LittleEndianStringEncoding];
	const uint32_t remote = order->windowId;
	onMain(^{
		titles[@(remote)] = title;
		update();
	});
}

static BOOL windowCreate(rdpContext* context, const WINDOW_ORDER_INFO* order, const WINDOW_STATE_ORDER* state)
{
	noteTitle(order, state);
	return nextCreate(context, order, state);
}

static BOOL windowUpdate(rdpContext* context, const WINDOW_ORDER_INFO* order, const WINDOW_STATE_ORDER* state)
{
	noteTitle(order, state);
	return nextUpdate(context, order, state);
}

static BOOL windowDelete(rdpContext* context, const WINDOW_ORDER_INFO* order)
{
	const uint32_t remote = order->windowId;
	onMain(^{
		[titles removeObjectForKey:@(remote)];
		[programs removeObjectForKey:@(remote)];
		// Windows may give the id to another window later.
		for (MWBWindow* w in windows.allValues)
			if (w.remoteId == remote)
				[windows removeObjectForKey:@(w.sdlId)];
		update();
	});
	return nextDelete(context, order);
}

static NSString* lowercase(const WCHAR* text, size_t size)
{
	NSUInteger length = 0;
	while (length < size && text[length])
		length++;
	return [NSString stringWithCharacters:(const unichar*)text length:length].lowercaseString;
}

static UINT appId(RailClientContext* rail, const RAIL_GET_APPID_RESP_EX* response)
{
	NSString* program = lowercase(response->processImageName, ARRAYSIZE(response->processImageName));
	NSString* app = lowercase(response->applicationID, ARRAYSIZE(response->applicationID));
	// Packaged apps share one frame program, and Control Panel is part of File
	// Explorer, so these go by their app id. Such ids are "package!app".
	if (([program hasSuffix:@"\\applicationframehost.exe"] && [app containsString:@"!"]) ||
	    [app isEqualToString:@"microsoft.windows.controlpanel"])
		program = app;
	// In a RemoteApp session this process shows the File Explorer windows.
	if ([program hasSuffix:@"\\shellappruntime.exe"])
		program = @"c:\\windows\\explorer.exe";
	const uint32_t remote = response->windowID;
	if (program.length)
		onMain(^{
			programs[@(remote)] = program;
			update();
		});

	if (!nextAppId)
		return CHANNEL_RC_OK;
	RAIL_GET_APPID_RESP_ORDER basic = { .windowId = remote };
	memcpy(basic.applicationId, response->applicationID, sizeof(basic.applicationId));
	return nextAppId(rail, &basic);
}

/// The last call before Windows starts to send windows.
static UINT information(RailClientContext* rail, const RAIL_CLIENT_STATUS_ORDER* status)
{
	RAIL_CLIENT_STATUS_ORDER extended = *status;
	extended.flags |= kExtendedAppIdSupported;
	return nextInformation(rail, &extended);
}

static void channelConnected(void* context, const ChannelConnectedEventArgs* e)
{
	if (strcmp(e->name, RAIL_SVC_CHANNEL_NAME) != 0)
		return;
	// May run before and after FreeRDP sets its own callbacks; only ever wrap
	// what isn't ours yet.
	RailClientContext* rail = e->pInterface;
	nextAppId = rail->ServerGetAppIdResponse;
	rail->ServerGetAppidResponseExtended = appId;
	if (rail->ClientInformation != information)
	{
		nextInformation = rail->ClientInformation;
		rail->ClientInformation = information;
	}
	rdpWindowUpdate* window = ((rdpContext*)context)->update->window;
	if (window->WindowCreate && window->WindowCreate != windowCreate)
	{
		nextCreate = window->WindowCreate;
		window->WindowCreate = windowCreate;
	}
	if (window->WindowUpdate && window->WindowUpdate != windowUpdate)
	{
		nextUpdate = window->WindowUpdate;
		window->WindowUpdate = windowUpdate;
	}
	if (window->WindowDelete && window->WindowDelete != windowDelete)
	{
		nextDelete = window->WindowDelete;
		window->WindowDelete = windowDelete;
	}
}

// MARK: - Replaced functions

static int subscribe(wPubSub* pubSub, const char* event, ...)
{
	va_list arguments;
	va_start(arguments, event);
	void* handler = va_arg(arguments, void*);
	va_end(arguments);
	const int result = PubSub_Subscribe(pubSub, event, handler);
	// After each of FreeRDP's own handlers, so that ours sees what they set.
	if (strcmp(event, "ChannelConnected") == 0)
		(void)PubSub_Subscribe(pubSub, event, channelConnected);
	return result;
}

static SDL_Window* createWindow(SDL_PropertiesID properties)
{
	SDL_Window* result = SDL_CreateWindowWithProperties(properties);
	if (result)
	{
		MWBWindow* w = [[MWBWindow alloc] init];
		w.sdlId = SDL_GetWindowID(result);
		w.window = (__bridge NSWindow*)SDL_GetPointerProperty(SDL_GetWindowProperties(result),
		                                                      SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, NULL);
		onMain(^{
			windows[@(w.sdlId)] = w;
			update();
		});
	}
	return result;
}

static void destroyWindow(SDL_Window* window)
{
	const SDL_WindowID sdlId = SDL_GetWindowID(window);
	SDL_DestroyWindow(window);
	onMain(^{
		[windows removeObjectForKey:@(sdlId)];
		update();
	});
}

static bool showWindow(SDL_Window* window)
{
	const bool result = SDL_ShowWindow(window);
	onMain(^{ update(); });
	return result;
}

static bool hideWindow(SDL_Window* window)
{
	const bool result = SDL_HideWindow(window);
	onMain(^{ update(); });
	return result;
}

static bool setTitle(SDL_Window* window, const char* title)
{
	const bool result = SDL_SetWindowTitle(window, title);
	onMain(^{ update(); });
	return result;
}

/// Keeps the window's icon, for programs that have no launcher with an icon.
static bool setIcon(SDL_Window* window, SDL_Surface* surface)
{
	MWBWindow* w = NSThread.isMainThread ? windows[@(SDL_GetWindowID(window))] : nil;
	SDL_Surface* rgba = w ? SDL_ConvertSurface(surface, SDL_PIXELFORMAT_RGBA32) : NULL;
	if (rgba)
	{
		NSBitmapImageRep* bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
		                                                                   pixelsWide:rgba->w
		                                                                   pixelsHigh:rgba->h
		                                                                bitsPerSample:8
		                                                              samplesPerPixel:4
		                                                                     hasAlpha:YES
		                                                                     isPlanar:NO
		                                                               colorSpaceName:NSDeviceRGBColorSpace
		                                                                 bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
		                                                                  bytesPerRow:rgba->w * 4
		                                                                 bitsPerPixel:32];
		for (int y = 0; y < rgba->h; y++)
			memcpy(bitmap.bitmapData + y * bitmap.bytesPerRow, (char*)rgba->pixels + y * rgba->pitch, rgba->w * 4);
		const char* dir = getenv("XDG_RUNTIME_DIR");
		NSString* file = [@(dir ?: "/nonexistent")
		    stringByAppendingPathComponent:[NSString stringWithFormat:@"icon-%u.png", w.sdlId]];
		if ([[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:file atomically:YES])
			w.iconFile = file;
		SDL_DestroySurface(rgba);
	}
	return SDL_SetWindowIcon(window, surface);
}

#define REPLACE(original, replacement)                                                    \
	__attribute__((used, section("__DATA,__interpose"))) static struct                    \
	{                                                                                     \
		const void* with;                                                                 \
		const void* what;                                                                 \
	} interpose_##original = { (const void*)replacement, (const void*)original };

REPLACE(PubSub_Subscribe, subscribe)
REPLACE(SDL_CreateWindowWithProperties, createWindow)
REPLACE(SDL_DestroyWindow, destroyWindow)
REPLACE(SDL_ShowWindow, showWindow)
REPLACE(SDL_HideWindow, hideWindow)
REPLACE(SDL_SetWindowTitle, setTitle)
REPLACE(SDL_SetWindowIcon, setIcon)

__attribute__((constructor)) static void load(void)
{
	// Children must not load this library.
	unsetenv("DYLD_INSERT_LIBRARIES");
	windows = [NSMutableDictionary dictionary];
	titles = [NSMutableDictionary dictionary];
	programs = [NSMutableDictionary dictionary];
	launched = [NSMutableDictionary dictionary];
	requests = [[MWBRequests alloc] init];
	NSDistributedNotificationCenter* center = NSDistributedNotificationCenter.defaultCenter;
	const NSNotificationSuspensionBehavior now = NSNotificationSuspensionBehaviorDeliverImmediately;
	[center addObserver:requests selector:@selector(query:) name:kQuery object:nil suspensionBehavior:now];
	[center addObserver:requests selector:@selector(raise:) name:kRaise object:nil suspensionBehavior:now];
	[center addObserver:requests selector:@selector(close:) name:kClose object:nil suspensionBehavior:now];
	[NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification
	                                                object:nil
	                                                 queue:NSOperationQueue.mainQueue
	                                            usingBlock:^(NSNotification* note) { retargetQuit(NSApp.mainMenu); }];
}

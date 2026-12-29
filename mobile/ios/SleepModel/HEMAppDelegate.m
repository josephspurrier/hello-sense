#import <UserNotifications/UserNotifications.h>

#import <Bugsnag/Bugsnag.h>

#import <SenseKit/SenseKit.h>

#import "Sense-Swift.h"

#import "HEMAppDelegate.h"
#import "HEMSleepQuestionsViewController.h"
#import "HEMAlarmListViewController.h"
#import "HEMStyledNavigationViewController.h"
#import "HEMLogUtils.h"
#import "HEMOnboardingStoryboard.h"
#import "HEMAudioCache.h"
#import "HEMStyledNavigationViewController.h"
#import "HEMAuthenticationViewController.h"
#import "HEMConfig.h"
#import "HEMMainStoryboard.h"
#import "HEMSegmentProvider.h"
#import "HEMDebugController.h"
#import "HEMAccountService.h"
#import "HEMHealthKitService.h"
#import "HEMShortcutService.h"
#import "HEMFacebookService.h"

#import "Sense-Swift.h"

@interface HEMAppDelegate() <UNUserNotificationCenterDelegate>

@property (nonatomic, strong) PushNotificationService* pushService;
@property (nonatomic, strong) NightModeService* nightModeService;
@property (nonatomic, strong) HEMLocationService* locationService;
@property (nonatomic, copy) NSDictionary* openedNotificationInfo;

@end

@implementation HEMAppDelegate

static NSString* const kHEMAppExtRoom = @"room";

static NSString* const HEMAppFirstLaunch = @"HEMAppFirstLaunch";
static NSString* const HEMApiXVersionHeader = @"X-Client-Version";
static NSString* const HEMApiUserAgentFormat = @"%@/%@ Platform/iOS OS/%@";

static NSString* const HEMShortcutTypeAddAlarm = @"is.hello.sense.shortcut.addalarm";
static NSString* const HEMShortcutTypeEditAlarms = @"is.hello.sense.shortcut.editalarms";

- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
    // must be set before launch finishes to hear about the notification that
    // launched the app
    [[UNUserNotificationCenter currentNotificationCenter] setDelegate:self];

    // order matters
    [self configureProperties];
    [self configureAPI];
    [self configureCrashReport];
    
    [self loadTheme];
    
    [HEMDebugController disableDebugMenuIfNeeded];
    [HEMLogUtils enableLogger];
    [SENAnalytics enableAnalytics];

    [self deauthorizeIfNeeded];
    [self renewPushNotificationToken];
    [self listenForAuthorizationChanges];
    // the window is created when the scene connects, see HEMSceneDelegate
    
    return YES;
}

- (void)handleOpenURLContexts:(NSSet<UIOpenURLContext*>*)contexts {
    for (UIOpenURLContext* context in contexts) {
        [self openURL:[context URL]
    sourceApplication:[[context options] sourceApplication]
           annotation:[[context options] annotation]];
    }
}

- (BOOL)openURL:(NSURL *)url
sourceApplication:(NSString *)sourceApplication
     annotation:(id)annotation {
    UIApplication* application = [UIApplication sharedApplication];
    HEMFacebookService* fb = [HEMFacebookService new];
    if (![fb open:application url:url source:sourceApplication annotation:annotation]) {
        NSString* fullPath = [NSString stringWithFormat:@"%@%@", [url host], [url path]];
        HEMShortcutAction action = [HEMShortcutService actionForType:fullPath];
        if (action != HEMShortcutActionUnknown) {
            [self performShortcutAction:action data:nil];
        }
    }
    return YES;
}

- (BOOL)performShortcutAction:(HEMShortcutAction)action data:(id)data {
    BOOL performed = NO;
    RootViewController* rootVC = [RootViewController currentRootViewController];
    if ([rootVC conformsToProtocol:@protocol(ShortcutHandler)]) {
        id<ShortcutHandler> handler = (id) rootVC;
        if ([handler canHandleActionWithAction:action]) {
            [handler takeActionWithAction:action data:data];
            performed = YES;
        }
    }
    return performed;
}

- (BOOL)handleShortcutItem:(UIApplicationShortcutItem *)shortcutItem {
    NSString *shortcutType = shortcutItem.type;
    DDLogDebug(@"incoming shortcut %@", shortcutType);
    BOOL handled = NO;
    HEMShortcutAction action = [HEMShortcutService actionForType:shortcutType];
    if (action != HEMShortcutActionUnknown) {
        handled = [self performShortcutAction:action data:nil];
    }
    return handled;
}

- (MainViewController*)mainViewController {
    RootViewController* rootVC = [RootViewController currentRootViewController];
    MainViewController* mainVC = [rootVC mainViewController];
    return mainVC;
}

// UIKit does not call applicationDidBecomeActive: on an app that uses scenes, so
// HEMSceneDelegate calls this instead.
- (void)handleDidBecomeActive {
    [[UIApplication sharedApplication] clearBadgeFromNotification];
    if (![self deauthorizeIfNeeded]) {
        [self loadTheme];
        [self syncData];
    }
    // after loadTheme, which rebuilds every tab when the theme changes and would
    // throw away wherever the notification navigated to
    [self showOpenedNotification];
}
    
- (void)loadTheme {
    [SenseStyle loadSavedThemeWithAuto:YES]; // load whatever first, then override as needed
    
    if (![self nightModeService]) {
        [self setNightModeService:[NightModeService new]];
    }
    
    if ([[self nightModeService] isScheduled]) {
        BOOL override = [[self mainViewController] showingMainTabs];
        [[self nightModeService] loadThemeWithOverride:override];
        // update lat / long
        if (![self locationService]) {
            [self setLocationService:[HEMLocationService new]];
        }
        switch ([[self locationService] authorizationStatus]) {
            case HEMLocationAuthStatusAuthorized: {
                __block BOOL updated = NO;
                __weak typeof(self) weakSelf = self;
                [[self locationService] quickLocation:^(HEMLocation* location, NSError * error) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (updated) {
                        return;
                    }
                    
                    updated = YES;
                    
                    if (location) {
                        [[strongSelf nightModeService] updateLocationWithLatitude:location.lat
                                                                        longitude:location.lon];
                    }
                }];
                break;
            }
            default:
                break;
        }
    }
}

- (void)configureProperties {
    [self setPushService:[PushNotificationService new]];
}

- (void)configureAPI {
    // User-Agent should be in the format: Sense/<App version> Platform/<iOS> OS/<Version>
    UIDevice* device = [UIDevice currentDevice];
    NSBundle* bundle = [NSBundle mainBundle];
    NSString* appName = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    NSString* version = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    NSString* osVersion = [device systemVersion];
    NSString* userAgent = [NSString stringWithFormat:HEMApiUserAgentFormat, appName, version, osVersion];
    NSString* path = [HEMConfig stringForConfig:HEMConfAPIURL];
    NSString* clientID = [HEMConfig stringForConfig:HEMConfClientId];
    
    [SENAPIClient setBaseURLFromPath:path];
    [SENAPIClient setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    [SENAPIClient setValue:version forHTTPHeaderField:HEMApiXVersionHeader];
    [SENAuthorizationService setClientAppID:clientID];
    [SENAuthorizationService authorizeRequestsFromKeychain];
}

- (void)configureCrashReport {
    NSString* token = [HEMConfig stringForConfig:HEMConfCrashReportToken];
    // Debug ships an empty token deliberately, to keep crash reporting off. An
    // empty NSString is still truthy, and Bugsnag 6 throws on an empty API key
    // where Bugsnag 4 quietly accepted it, so the length has to be checked.
    if ([token length] > 0) {
        // Bugsnag 6 builds the configuration up front and starts with it,
        // rather than starting first and mutating a shared configuration.
        BugsnagConfiguration* bugsnagConfig = [[BugsnagConfiguration alloc] initWithApiKey:token];

        NSString* env = [HEMConfig stringForConfig:HEMConfEnvironmentName];
        if (env) {
            [bugsnagConfig setReleaseStage:env];
        }

        [Bugsnag startWithConfiguration:bugsnagConfig];

        NSString* accountId = [SENAuthorizationService accountIdOfAuthorizedUser];
        if (accountId) {
            // setUser moved onto Bugsnag itself and swapped name/email order.
            [Bugsnag setUser:accountId withEmail:nil andName:nil];
        }

    }
}

- (BOOL)deauthorizeIfNeeded {
    SENLocalPreferences* preferences = [SENLocalPreferences sharedPreferences];
    if (![preferences persistentPreferenceForKey:HEMAppFirstLaunch]) {
        [SENAuthorizationService deauthorize];
        [preferences setPersistentPreference:HEMAppFirstLaunch forKey:HEMAppFirstLaunch];
        return YES;
    }
    return NO;
}

- (void)createAndShowWindowInScene:(UIWindowScene*)scene {
    // The app delegate keeps owning the window, since the theme and several
    // controllers look it up through [UIApplication delegate].
    self.window = [[UIWindow alloc] initWithWindowScene:scene];
    // Without this the window is black, which shows wherever a controller's
    // view does not reach, such as behind the floating tab bar. The theme also
    // sets this when it is applied, but the window does not exist yet the first
    // time that runs.
    self.window.backgroundColor = [SenseStyle colorWithAClass:[UIViewController class]
                                                     property:ThemePropertyBackgroundColor];
    // loadTheme runs before this, so the theme could not reach the window on
    // launch; it keeps both of these in step on every later theme change.
    self.window.overrideUserInterfaceStyle = [SenseStyle isNightTheme]
                                           ? UIUserInterfaceStyleDark
                                           : UIUserInterfaceStyleLight;
    [self.window makeKeyWindow];
    self.window.rootViewController = [HEMMainStoryboard instantiateRootViewController];
    [self.window makeKeyAndVisible];
    // loadTheme ran before any of this existed, so its pass over the view
    // hierarchy had nothing to walk. Apply it again now that it does.
    [SenseStyle reapplyTheme];
}

#pragma mark - Data sync

- (void)syncData {
    BOOL finishedOnboarding = [[HEMOnboardingService sharedService] hasFinishedOnboarding];
    BOOL signedIn = [SENAuthorizationService isAuthorized];
    
    if (signedIn && finishedOnboarding) {
        // pre fetch account information so that it's readily availble to the user
        // when the account is accessed.  This is per discussion with design and James
        HEMAccountService* acctService = [HEMAccountService sharedService];
        [acctService refreshWithPhoto:YES completion:^(SENAccount * account, NSDictionary<NSNumber *,SENPreference *> * preferences) {
            [SENAnalytics trackUserSession:account];
        }];
        // write timeline data in to Health app, if enabled and data is available
        [self syncHealthKit];
    }
}

/**
 * Sync sleep data to the Health app if available.  If data has already been written
 * for the day, this will have no effect.
 */
- (void)syncHealthKit {
    [[HEMHealthKitService sharedService] sync:^(NSError *error) {
        if (error != nil) {
            switch ([error code]) {
                case HEMHKServiceErrorAlreadySynced:
                    DDLogVerbose(@"healthkit has already been synced, ignore");
                    break; // do nothing
                case HEMHKServiceErrorNotAuthorized: {
                    NSDictionary* props = @{kHEMAnalyticsEventPropHealthKit : kHEManaltyicsEventStatusDenied};
                    [SENAnalytics setUserProperties:props];
                    break;
                }
                case HEMHKServiceErrorNotSupported: {
                    NSDictionary* props = @{kHEMAnalyticsEventPropHealthKit : kHEManaltyicsEventStatusNotSupported};
                    [SENAnalytics setUserProperties:props];
                    break;
                }
                case HEMHKServiceErrorNotEnabled: {
                    NSDictionary* props = @{kHEMAnalyticsEventPropHealthKit : kHEManaltyicsEventStatusDisabled};
                    [SENAnalytics setUserProperties:props];
                    break;
                }
                case HEMHKServiceErrorNoDataToWrite:
                default:
                    [SENAnalytics trackError:error withEventName:kHEMAnalyticsEventWarning];
                    break;
            }
        } else {
            [SENAnalytics track:HEMAnalyticsEventHealthSync];
            [SENAnalytics setUserProperties:@{kHEMAnalyticsEventPropHealthKit : kHEManaltyicsEventStatusEnabled}];
        }
    }];
}

#pragma mark - Remote / Push Notifications

- (void)application:(UIApplication*)application
didReceiveRemoteNotification:(nonnull NSDictionary *)userInfo
fetchCompletionHandler:(nonnull void (^)(UIBackgroundFetchResult))completionHandler {
    // opened notifications go to didReceiveNotificationResponse: instead
    DDLogVerbose(@"received remote notification %@ in background or foreground", userInfo);
    completionHandler(UIBackgroundFetchResultNoData);
}

- (void)userNotificationCenter:(UNUserNotificationCenter*)center
didReceiveNotificationResponse:(UNNotificationResponse*)response
         withCompletionHandler:(void (^)(void))completionHandler {
    if ([[response actionIdentifier] isEqualToString:UNNotificationDefaultActionIdentifier]) {
        [self setOpenedNotificationInfo:[[[[response notification] request] content] userInfo]];
        // otherwise there may be no window yet, so wait to become active
        if ([[UIApplication sharedApplication] applicationState] == UIApplicationStateActive) {
            [self showOpenedNotification];
        }
    }
    completionHandler();
}

- (void)showOpenedNotification {
    NSDictionary* info = [self openedNotificationInfo];
    if (!info) {
        return;
    }
    [self setOpenedNotificationInfo:nil];
    
    PushNotification* notification = [[PushNotification alloc] initWithInfo:info];
    HEMShortcutAction action = [HEMShortcutService actionForNotification:notification];
    if (action != HEMShortcutActionUnknown) {
        [self performShortcutAction:action data:notification];
    }
    [SENAnalytics trackPushNotification:notification];
}

- (void)application:(UIApplication*)application didRegisterUserNotificationSettings:(nonnull UIUserNotificationSettings *)notificationSettings {
    if (![application renewPushNotificationToken] && [application shouldShowPushSettings]) {
        [application showPushSettings];
    }
}

- (void)application:(UIApplication*)application didRegisterForRemoteNotificationsWithDeviceToken:(NSData*)deviceToken {
    DDLogVerbose(@"received push notification token");
    [[self pushService] uploadPushTokenWithData:deviceToken];
}

- (void)application:(UIApplication*)application didFailToRegisterForRemoteNotificationsWithError:(nonnull NSError *)error {
    [SENAnalytics trackError:error];
}

- (void)renewPushNotificationToken {
    if ([[self pushService] canRegisterForPushNotifications]) {
        [[UIApplication sharedApplication] renewPushNotificationToken];
    }
}

#pragma mark - Account changes

- (void)listenForAuthorizationChanges {
    NSNotificationCenter* center = [NSNotificationCenter defaultCenter];
    [center addObserver:self
               selector:@selector(reset)
                   name:SENAuthorizationServiceDidDeauthorizeNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(didSignIn)
                   name:SENAuthorizationServiceDidAuthorizeNotification
                 object:nil];
}

- (void)didSignIn {
    [self loadTheme];
    
    if ([[HEMOnboardingService sharedService] hasFinishedOnboarding]) {
        [self renewPushNotificationToken];
    }
}

- (void)reset {
    SENClearModel();
    [HEMAudioCache clearCache];
    [SENAnalytics reset:nil];
    [[SENLocalPreferences sharedPreferences] removeSessionPreferences];
    [[HEMOnboardingService sharedService] reset];
    [[SENServiceDevice sharedService] reset];
    [SenseStyle reset];
}

@end

#pragma mark - Scene

// iOS 27 traps at launch in any app built with its SDK that has not adopted the
// scene lifecycle. There is only ever one scene (see UIApplicationSceneManifest
// in Sense-Info.plist), so this just forwards to the app delegate.
@implementation HEMSceneDelegate

- (HEMAppDelegate*)appDelegate {
    return (HEMAppDelegate*) [[UIApplication sharedApplication] delegate];
}

- (UIWindow*)window {
    return [[self appDelegate] window];
}

- (void)setWindow:(UIWindow*)window {
    [[self appDelegate] setWindow:window];
}

- (void)scene:(UIScene*)scene
willConnectToSession:(UISceneSession*)session
      options:(UISceneConnectionOptions*)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) {
        return;
    }
    HEMAppDelegate* appDelegate = [self appDelegate];
    [appDelegate createAndShowWindowInScene:(UIWindowScene*) scene];
    // on a cold launch these arrive here and not through the methods below
    [appDelegate handleOpenURLContexts:[connectionOptions URLContexts]];
    if ([connectionOptions shortcutItem]) {
        [appDelegate handleShortcutItem:[connectionOptions shortcutItem]];
    }
}

- (void)sceneDidBecomeActive:(UIScene*)scene {
    [[self appDelegate] handleDidBecomeActive];
}

- (void)scene:(UIScene*)scene openURLContexts:(NSSet<UIOpenURLContext*>*)URLContexts {
    [[self appDelegate] handleOpenURLContexts:URLContexts];
}

- (void)windowScene:(UIWindowScene*)windowScene
performActionForShortcutItem:(UIApplicationShortcutItem*)shortcutItem
  completionHandler:(void (^)(BOOL))completionHandler {
    completionHandler([[self appDelegate] handleShortcutItem:shortcutItem]);
}

@end

#import <Cocoa/Cocoa.h>
#import <CoreAudio/CoreAudio.h>

typedef AudioObjectID ID;
ID outputDevice(void);
NSString *deviceName(ID d);
float masterVolume(ID d);
BOOL setMaster(ID d, float value);
NSDictionary<NSString*,NSDictionary*> *audioApps(void);
int testAudio(void);

@interface Route : NSObject
@property(nonatomic,readonly) float peak;
@property(nonatomic,readonly) BOOL live;
- (NSString*)start:(NSArray<NSNumber*>*)ids device:(ID)d gain:(float)gain;
- (void)adjust:(float)value;
- (void)stop;
@end
NSString * _Nullable connectRoute(Route * _Nonnull route, NSArray<NSNumber*> * _Nonnull ids, ID device, float gain);
void observePlayback(void (^ _Nonnull callback)(void));
void watchProcesses(void);

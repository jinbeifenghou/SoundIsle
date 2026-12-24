#import "Audio.h"
#import <dlfcn.h>
#import <libproc.h>
#import <stdatomic.h>

// Public macOS 14.2 API, also buildable with the 13.3 command line SDK.
@protocol TapAPI
- (instancetype)initStereoMixdownOfProcesses:(NSArray*)ids;
- (void)setPrivate:(BOOL)value;
- (void)setMuteBehavior:(NSInteger)value;
- (void)setName:(NSString*)name;
- (NSUUID*)UUID;
@end
static const UInt32 global=kAudioObjectPropertyScopeGlobal, outScope=kAudioObjectPropertyScopeOutput;
static BOOL readProp(ID obj,UInt32 sel,UInt32 scope,UInt32 element,void *p,UInt32 size){
    AudioObjectPropertyAddress a={sel,scope,element};
    return obj && !AudioObjectGetPropertyData(obj,&a,0,NULL,&size,p);
}
static UInt32 number(ID obj,UInt32 sel){
    UInt32 n=0; readProp(obj,sel,global,0,&n,sizeof n); return n;
}
static NSString *stringProp(ID obj,UInt32 sel){
    CFStringRef s=NULL;
    return readProp(obj,sel,global,0,&s,sizeof s)?CFBridgingRelease(s):nil;
}
static NSArray *objects(ID obj,UInt32 sel,UInt32 scope){
    AudioObjectPropertyAddress a={sel,scope,0};
    UInt32 bytes=0;
    if(AudioObjectGetPropertyDataSize(obj,&a,0,NULL,&bytes)||!bytes)return @[];
    NSMutableData *data=[NSMutableData dataWithLength:bytes];
    ID *list=data.mutableBytes;
    NSMutableArray *result=[NSMutableArray array];
    if(!AudioObjectGetPropertyData(obj,&a,0,NULL,&bytes,list))
        for(int i=0;i<bytes/sizeof(ID);i++)[result addObject:@(list[i])];
    return result;
}
ID outputDevice(void){return number(1,kAudioHardwarePropertyDefaultOutputDevice);}
NSString *deviceName(ID d){return stringProp(d,kAudioObjectPropertyName)?:@"无输出设备";}
static UInt32 volumeKey(ID d){
    for(NSNumber *key in @[@((UInt32)'vmvc'),@((UInt32)'volm')]){
        AudioObjectPropertyAddress a={key.unsignedIntValue,outScope,0};
        Boolean ok=false;
        if(d && !AudioObjectIsPropertySettable(d,&a,&ok)&&ok)return a.mSelector;
    }
    return 0;
}
float masterVolume(ID d){
    float v=-1; UInt32 key=volumeKey(d);
    if(key)readProp(d,key,outScope,0,&v,sizeof v);
    return v;
}
BOOL setMaster(ID d,float v){
    AudioObjectPropertyAddress a={volumeKey(d),outScope,0};
    return a.mSelector && !AudioObjectSetPropertyData(d,&a,0,NULL,sizeof v,&v);
}

NSDictionary *audioApps(void){
    NSMutableDictionary *apps=[NSMutableDictionary dictionary];
    for(NSNumber *obj in objects(1,'prs#',global)){
        ID oid=obj.unsignedIntValue;
        pid_t pid=number(oid,'ppid');
        if(pid<=1||pid==getpid())continue;
        BOOL playing=number(oid,'piro');
        char path[PROC_PIDPATHINFO_MAXSIZE]={0};
        proc_pidpath(pid,path,sizeof path);
        NSString *file=[NSString stringWithUTF8String:path];
        NSRange end=[file rangeOfString:@".app/"];
        NSRunningApplication *running=[NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bundle=end.location==NSNotFound?running.bundleURL.path:[file substringToIndex:NSMaxRange(end)-1];
        NSString *key=(bundle?[NSBundle bundleWithPath:bundle].bundleIdentifier:nil)?:running.bundleIdentifier?:stringProp(oid,'pbid');
        if(!key.length||[key isEqual:NSBundle.mainBundle.bundleIdentifier]||[key isEqual:@"com.apple.audio.coreaudiod"])continue;
        if(!playing && ![bundle.pathExtension isEqual:@"app"])continue;
        NSMutableDictionary *entry=apps[key];
        if(!entry){
            NSString *name=bundle?[NSFileManager.defaultManager displayNameAtPath:bundle]:running.localizedName;
            if([name hasSuffix:@".app"])name=name.stringByDeletingPathExtension;
            entry=[@{@"name":name?:key,@"path":bundle?:@"",@"ids":[NSMutableArray array],@"playing":@NO} mutableCopy];
            apps[key]=entry;
        }
        [entry[@"ids"] addObject:obj];
        if(playing)entry[@"playing"]=@YES;
    }
    return apps;
}

typedef struct {
    _Atomic float target,peak;
    atomic_bool called,invalid;
    float current;
    UInt32 skip;
} Mix;
static UInt32 channels(const AudioBufferList *list){
    UInt32 n=0;
    for(UInt32 i=0;i<list->mNumberBuffers;i++)n+=list->mBuffers[i].mNumberChannels;
    return n;
}
typedef struct {float *samples; UInt32 stride,count;} Lane;
static Lane lane(const AudioBufferList *list,UInt32 index){
    for(UInt32 i=0;i<list->mNumberBuffers;i++){
        const AudioBuffer *b=&list->mBuffers[i];
        UInt32 n=b->mNumberChannels;
        if(index<n && b->mData)return (Lane){(float*)b->mData+index,n,b->mDataByteSize/(4*n)};
        if(index<n)break;
        index-=n;
    }
    return (Lane){0};
}
// HAL supplies Float32 client buffers. The private aggregate appends the stereo tap
// after any physical inputs. Never mix physical input channels into the output.
static OSStatus render(ID device,const AudioTimeStamp *now,const AudioBufferList *in,
 const AudioTimeStamp *it,AudioBufferList *out,const AudioTimeStamp *ot,void *ctx){
    Mix *m=ctx;
    for(UInt32 i=0;i<out->mNumberBuffers;i++){
        AudioBuffer b=out->mBuffers[i];
        if(b.mData)memset(b.mData,0,b.mDataByteSize);
    }
    if(channels(in)!=m->skip+2){m->invalid=true;return 0;}
    Lane l=lane(in,m->skip),r=lane(in,m->skip+1),a=lane(out,0),b=lane(out,1);
    UInt32 frames=MIN(MIN(l.count,r.count),MIN(a.count,b.count));
    if(!frames){m->invalid=true;return 0;}
    float g=m->current,target=m->target,peak=0;
    for(UInt32 i=0;i<frames;i++){
        g+=0.01f*(target-g);
        float x=l.samples[i*l.stride]*g,y=r.samples[i*r.stride]*g;
        a.samples[i*a.stride]=x;b.samples[i*b.stride]=y;
        peak=fmaxf(peak,fmaxf(fabsf(x),fabsf(y)));
    }
    m->current=fabsf(g-target)<1e-6f?target:g;
    m->peak=fmaxf(peak,0.94f*m->peak); m->called=true;
    return 0;
}
static int formatChannels(ID dev,UInt32 scope){
    int n=0;
    for(NSNumber *s in objects(dev,kAudioDevicePropertyStreams,scope)){
        AudioStreamBasicDescription f={0};
        if(!readProp(s.unsignedIntValue,kAudioStreamPropertyVirtualFormat,global,0,&f,sizeof f)||
           f.mFormatID!=kAudioFormatLinearPCM||!(f.mFormatFlags&kAudioFormatFlagIsFloat)||f.mBitsPerChannel!=32)return -1;
        n+=f.mChannelsPerFrame;
    }
    return n;
}
@implementation Route {
    ID _tap,_aggregate;
    AudioDeviceIOProcID _proc;
    Mix _mix;
}
- (float)peak{return _mix.peak;}
- (BOOL)live{return _mix.called&&!_mix.invalid;}
- (void)adjust:(float)value{_mix.target=value;}
- (NSString*)start:(NSArray*)ids device:(ID)d gain:(float)gain {
    OSStatus (*create)(id,ID*)=dlsym(RTLD_DEFAULT,"AudioHardwareCreateProcessTap");
    Class cls=NSClassFromString(@"CATapDescription");
    if(!create||!cls)return @"需要 macOS 14.2 或更高版本";
    NSString *uid=stringProp(d,kAudioDevicePropertyDeviceUID);
    if(!uid||!ids.count)return @"输出设备或应用已断开";
    int skip=formatChannels(d,kAudioObjectPropertyScopeInput);
    if(skip<0||formatChannels(d,outScope)!=2)return @"当前仅支持双声道浮点输出";
    _mix.skip=skip;_mix.current=gain;_mix.target=gain;
    id<TapAPI> desc=[(id<TapAPI>)[cls alloc] initStereoMixdownOfProcesses:ids];
    [desc setPrivate:YES];[desc setName:@"声屿 · 应用音量"];[desc setMuteBehavior:2];
    OSStatus e=create(desc,&_tap);
    if(e)return [NSString stringWithFormat:@"无法接入应用音频 (%d)",e];
    NSDictionary *config=@{@"name":@"声屿 · 混音",@"uid":NSUUID.UUID.UUIDString,
      @"private":@YES,@"stacked":@NO,@"master":uid,@"subdevices":@[@{@"uid":uid}],
      @"tapautostart":@YES,@"taps":@[@{@"uid":desc.UUID.UUIDString,@"drift":@YES}]};
    e=AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)config,&_aggregate);
    if(!e)e=AudioDeviceCreateIOProcID(_aggregate,render,&_mix,&_proc);
    if(!e)e=AudioDeviceStart(_aggregate,_proc);
    if(e){[self stop];return [NSString stringWithFormat:@"启动失败 (%d)，请检查录音权限",e];}
    return nil;
}
- (void)stop{
    if(_proc){AudioDeviceStop(_aggregate,_proc);AudioDeviceDestroyIOProcID(_aggregate,_proc);_proc=NULL;}
    if(_aggregate){AudioHardwareDestroyAggregateDevice(_aggregate);_aggregate=0;}
    if(_tap){
        OSStatus (*destroy)(ID)=dlsym(RTLD_DEFAULT,"AudioHardwareDestroyProcessTap");
        if(destroy)destroy(_tap);
        _tap=0;
    }
}
- (void)dealloc{[self stop];}
@end
int testAudio(void){
    float src[]={1,-1,.4,-.4},dst[4];
    AudioBufferList in={1,{{2,sizeof src,src}}},out={1,{{2,sizeof dst,dst}}};
    Mix m={.target=.5,.current=.5};
    render(0,NULL,&in,NULL,&out,NULL,&m);
    for(int i=0;i<4;i++)if(dst[i]!=src[i]*.5)return 1;
    float left[]={1,.5},right[]={-.25,-1},physical[]={.8,.8};
    struct {UInt32 count;AudioBuffer buffers[3];} split={3,{{1,8,physical},{1,8,left},{1,8,right}}};
    m.skip=1;
    render(0,NULL,(AudioBufferList*)&split,NULL,&out,NULL,&m);
    if(dst[0]!=.5||dst[1]!=-.125||dst[2]!=.25||dst[3]!=-.5)return 2;
    m.current=0;m.target=0;
    render(0,NULL,(AudioBufferList*)&split,NULL,&out,NULL,&m);
    for(int i=0;i<4;i++)if(dst[i]!=0)return 3;
    m.skip=0;
    render(0,NULL,(AudioBufferList*)&split,NULL,&out,NULL,&m);
    if(!m.invalid)return 4;
    NSLog(@"PASS: gain, stereo, mute, layout guard. %@ (%d channels), %lu apps",deviceName(outputDevice()),formatChannels(outputDevice(),outScope),(unsigned long)audioApps().count);
    return 0;
}
NSString *connectRoute(Route *route, NSArray *ids, ID device, float gain){
    return [route start:ids device:device gain:gain];
}

// Refresh on playback transitions, keeping the timer as a fallback for device changes.
static AudioObjectPropertyListenerBlock listener;
void observePlayback(void (^callback)(void)){
    listener=^(UInt32 n,const AudioObjectPropertyAddress *addresses){callback();};
    AudioObjectPropertyAddress a={'prs#',global,0};
    AudioObjectAddPropertyListenerBlock(1,&a,dispatch_get_main_queue(),listener);
}
void watchProcesses(void){
    static NSSet *watched;
    NSSet *current=[NSSet setWithArray:objects(1,'prs#',global)];
    AudioObjectPropertyAddress a={'piro',global,0};
    for(NSNumber *obj in watched)if(![current containsObject:obj])
        AudioObjectRemovePropertyListenerBlock(obj.unsignedIntValue,&a,dispatch_get_main_queue(),listener);
    for(NSNumber *obj in current)if(![watched containsObject:obj] && number(obj.unsignedIntValue,'ppid')!=getpid())
        AudioObjectAddPropertyListenerBlock(obj.unsignedIntValue,&a,dispatch_get_main_queue(),listener);
    watched=current;
}

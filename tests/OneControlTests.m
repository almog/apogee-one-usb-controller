#import <CoreAudio/CoreAudio.h>
#include <assert.h>

// Keep Core Audio and USB access entirely inside the test process.
static Boolean no_audio_property(AudioObjectID object, const AudioObjectPropertyAddress *address) {
    (void)object;
    (void)address;
    return false;
}

#define AudioObjectHasProperty no_audio_property
#define main one_control_main
#include "../tools/one-control/main.m"
#undef main
#undef AudioObjectHasProperty

@interface FakeONE : NSObject
@property uint8_t pin;
@property int opens;
@property int closes;
@property int rangeReads;
@property int selectorReads;
@property(nonatomic, strong) NSMutableArray<NSString *> *writes;
@end

@implementation FakeONE
- (BOOL)sendDeviceRequest:(IOUSBDeviceRequest)request
                     data:(NSMutableData *)data
         bytesTransferred:(NSUInteger *)bytes
        completionTimeout:(NSTimeInterval)timeout
                    error:(NSError **)error {
    uint8_t unit = request.wIndex >> 8;
    uint8_t *value = data.mutableBytes;
    *bytes = data.length;
    if (!(request.bmRequestType & 0x80)) {
        if (request.bmRequestType == 0x40) {
            [self.writes addObject:[NSString stringWithFormat:@"vendor %u %u %u", request.bRequest,
                                    request.wIndex, data.length ? value[0] : 0]];
        } else if (data.length == 2) {
            [self.writes addObject:[NSString stringWithFormat:@"level %u %g", unit,
                                    fixed_db_to_double((int16_t)read_le16(value))]];
        } else {
            [self.writes addObject:[NSString stringWithFormat:@"switch %u %u", unit, value[0]]];
            if (unit == kInputSelectorUnit) self.pin = value[0];
        }
        return YES;
    }
    if (data.length == 1) {
        if (unit == kInputSelectorUnit) self.selectorReads++;
        value[0] = unit == kInputSelectorUnit ? self.pin : 1;
        return YES;
    }
    bool output = unit == kOutputFeatureUnit;
    bool external = unit == 11 || unit == 13;
    int db;
    switch (request.bRequest) {
        case kUACRequestGetCur: db = output ? -20 : 17; break;
        case kUACRequestGetMin:
            self.rangeReads++;
            db = output ? -64 : (external ? 10 : 0);
            break;
        case kUACRequestGetMax: db = output ? 0 : (external ? 63 : 45); break;
        case kUACRequestGetRes: db = 1; break;
        default: return NO;
    }
    write_le16(value, db * 256);
    return YES;
}
- (void)destroy { self.closes++; }
@end

static FakeONE *device;
static IOUSBHostDevice *open_fake(bool optional) {
    device.opens++;
    if (optional && device.pin == 0) return nil;
    return (id)device;
}

// Capture the helper's actual JSON and keep expected validation errors out of test logs.
static NSDictionary *check_command(int expected, const char *argv[], int line) {
    int argc = 0;
    while (argv[argc]) argc++;
    device.opens = device.selectorReads = 0;
    device.writes = [NSMutableArray array];
    FILE *capture = tmpfile();
    assert(capture);
    fflush(NULL);
    int saved_out = dup(STDOUT_FILENO);
    int saved_err = dup(STDERR_FILENO);
    dup2(fileno(capture), STDOUT_FILENO);
    dup2(fileno(capture), STDERR_FILENO);
    int result = run_one_control(argc, argv, open_fake);
    fflush(NULL);
    dup2(saved_out, STDOUT_FILENO);
    dup2(saved_err, STDERR_FILENO);
    close(saved_out);
    close(saved_err);
    rewind(capture);
    NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:fileno(capture) closeOnDealloc:NO];
    NSData *output = [file readDataToEndOfFile];
    fclose(capture);
    if (result != expected || (expected != 0 && device.writes.count != 0)) {
        fprintf(stderr, "Line %d: expected exit %d, got %d with %lu writes\n",
                line, expected, result, (unsigned long)device.writes.count);
        fwrite(output.bytes, 1, output.length, stderr);
        abort();
    }
    if (!expected && command_has_argument(argc, argv, "--json")) {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:output options:0 error:NULL];
        assert([json[@"ok"] boolValue]);
        return json;
    }
    return nil;
}

#define CHECK(code, ...) check_command(code, (const char *[]){"one-control", __VA_ARGS__, NULL}, __LINE__)

static void check_level_session(void) {
    device.opens = device.closes = device.rangeReads = 0;
    device.writes = [NSMutableArray array];
    @autoreleasepool {
        ONELevelSession *session = [[ONELevelSession alloc] initWithDevice:open_fake(false)];
        device.pin = 4;
        assert([session setGainDb:0 forPin:4]);
        assert([session setGainDb:45 forPin:4]);
        assert(![session setGainDb:12.5 forPin:4]); // 1 dB hardware steps
        assert(device.rangeReads == 1);
        assert([session setMonitorDb:-63 forPin:4]);
        assert([session setMonitorDb:0 forPin:4]);
        assert(([device.writes isEqual:@[@"level 9 0", @"level 9 45", @"vendor 2 63 127", @"vendor 2 63 64"]]));

        // A stale drag must never apply to a different source or switch it back.
        [device.writes removeAllObjects];
        device.pin = 3;
        assert(![session setGainDb:32 forPin:4]);
        assert(![session setMonitorDb:-10 forPin:4]);
        assert(device.writes.count == 0 && device.pin == 3);
        assert([session setGainDb:10 forPin:3]);
        assert([session setGainDb:63 forPin:3]);
        assert(device.rangeReads == 2);
        assert([session setMonitorDb:0 forPin:3]);
        assert([session setMonitorDb:-63 forPin:3]);
        assert(([device.writes isEqual:@[@"level 13 10", @"level 13 63", @"vendor 2 0 127", @"vendor 2 63 127"]]));

        [device.writes removeAllObjects];
        assert([session setOutputDb:-64]);
        assert([session setOutputDb:0]);
        assert(([device.writes isEqual:@[@"level 2 -64", @"level 2 0"]]));
        assert(device.opens == 1 && device.closes == 0);
    }
    assert(device.closes == 1);
}

int main(void) {
    @autoreleasepool {
        device = [FakeONE new];
        check_level_session();
        device.pin = 1;
        CHECK(64, "self-test", "--dry-run");
        assert(device.opens == 0);
        CHECK(64, "self-test", "--unknown");
        CHECK(0, "self-test");
        assert(device.writes.count == 8);

        const char *invalid[] = {"", "nan", "-inf", "1e999", "1e-999", "12x", NULL};
        for (int i = 0; invalid[i]; i++) {
            CHECK(64, "output", "--volume-db", invalid[i]);
            CHECK(64, "output", "--macos-volume-db", invalid[i]);
            CHECK(64, "input", "--source", "ext-48v-mic", "--gain-db", invalid[i]);
            CHECK(64, "monitor", "--volume-db", invalid[i]);
        }
        CHECK(1, "output", "--volume-db", "-256");
        CHECK(1, "output", "--volume-db", "-64.001");
        CHECK(1, "input", "--gain-db", "300");
        CHECK(64, "monitor", "--attenuation-db", "4294967296");
        CHECK(64, "monitor", "--attenuation-db", "-0.4");
        CHECK(64, "monitor", "--attenuation-db", "63.4");
        CHECK(64, "monitor", "--legacy-attenuation-db", "96.1");
        CHECK(64, "monitor", "--mix-levels", "--ext-mic-level", "", "--inst-int-level", "12");

        CHECK(64, "output", "--mute", "off", "--invalid");
        CHECK(64, "output", "--volume-db", "-30", "--headphone-mute", "bad");
        CHECK(1, "output", "--mute", "off", "--volume-db", "-65");
        CHECK(1, "output", "--mute", "off", "--macos-volume-db", "-20");
        CHECK(64, "output", "--volume-db", "-20", "--macos-volume-db", "-30");
        CHECK(1, "input", "--source", "ext-48v-mic", "--gain-db", "0");
        assert(device.pin == 1);
        CHECK(0, "output", "--mute", "on", "--volume-db", "-64", "--headphone-mute", "off");
        assert(([device.writes isEqual:@[@"switch 2 1", @"level 2 -64", @"switch 22 0"]]));
        CHECK(0, "input", "--source-pin", "3", "--gain-db", "58");
        assert(([device.writes isEqual:@[@"switch 7 3", @"level 13 58"]]));

        NSDictionary *preview = CHECK(0, "monitor", "--json", "--volume-db", "-48", "--dry-run");
        assert(device.selectorReads == 1 && device.writes.count == 0);
        assert([preview[@"dryRun"] boolValue] && ![preview[@"changed"] boolValue]);
        assert([preview[@"monitor"][@"source"][@"pin"] isEqual:@3]);
        assert([preview[@"monitor"][@"extMicLevel"] isEqual:@48]);
        assert([preview[@"monitor"][@"instIntLevel"] isEqual:@63]);
        device.pin = 4;
        preview = CHECK(0, "monitor", "--json", "--dry-run", "--attenuation-db", "18");
        assert(device.selectorReads == 1 && device.writes.count == 0);
        assert([preview[@"monitor"][@"extMicLevel"] isEqual:@63]);
        assert([preview[@"monitor"][@"instIntLevel"] isEqual:@18]);
        CHECK(0, "monitor", "--volume-db", "-18");
        assert([device.writes isEqual:@[@"vendor 2 63 82"]]);
        device.pin = 0;
        preview = CHECK(0, "monitor", "--json", "--volume-db", "-63", "--dry-run");
        assert(device.writes.count == 0 && !preview[@"monitor"][@"source"]);
        assert([preview[@"monitor"][@"rawLevel"] isEqual:@63]);
        CHECK(0, "monitor", "--dry-run", "--legacy-volume-db", "-96");
        assert(device.opens == 0 && device.writes.count == 0);
        CHECK(0, "monitor", "--mix-dry-run", "--ext-mic-level", "63", "--inst-int-level", "0");
        assert(device.opens == 0 && device.writes.count == 0);
        puts("one-control tests passed");
    }
}

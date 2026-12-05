#include "DisplayFrameClock.hpp"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <vector>

@interface MinfwmFrameTarget : NSObject {
@public
    std::function<void(int64_t)> callback;
    int64_t displayId;
}
- (void)tick:(CADisplayLink*)link;
@end

@implementation MinfwmFrameTarget
- (void)tick:(CADisplayLink*)link {
    @autoreleasepool {
        if (callback) callback(displayId);
    }
}
@end

namespace minfwm {

struct DisplayFrameClock::Impl {
    struct Entry { CADisplayLink* link; MinfwmFrameTarget* target; };
    std::vector<Entry> entries;
    id screenObserver = nil;
    std::function<void(int64_t)> callback;
    std::function<void()> screenChanged;
    bool paused = false;
};

DisplayFrameClock::DisplayFrameClock() : m_impl(std::make_unique<Impl>()) {}
DisplayFrameClock::~DisplayFrameClock() { stop(); }

bool DisplayFrameClock::start(std::function<void(int64_t)> callback, std::function<void()> screenChanged) {
    stop();
    m_impl->callback = std::move(callback);
    m_impl->screenChanged = std::move(screenChanged);
    m_impl->paused = false;
    for (NSScreen* screen in NSScreen.screens) {
        NSNumber* number = screen.deviceDescription[@"NSScreenNumber"];
        if (!number) continue;
        auto* target = [[MinfwmFrameTarget alloc] init];
        target->displayId = number.longLongValue;
        target->callback = m_impl->callback;
        CADisplayLink* link = [[screen displayLinkWithTarget:target selector:@selector(tick:)] retain];
        if (!link) { [target release]; continue; }
        [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        m_impl->entries.push_back({link, target});
    }
    // Refresh both display links and WindowManager's per-display state when
    // AppKit reports a topology or mode change.
    m_impl->screenObserver = [[NSNotificationCenter.defaultCenter
        addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification*) {
            const auto callbackCopy = m_impl->callback;
            const auto screenChangedCopy = m_impl->screenChanged;
            if (screenChangedCopy) screenChangedCopy();
            (void)start(callbackCopy, screenChangedCopy);
        }] retain];
    return !m_impl->entries.empty();
}

void DisplayFrameClock::stop() {
    if (m_impl->screenObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:m_impl->screenObserver];
        [m_impl->screenObserver release];
        m_impl->screenObserver = nil;
    }
    for (const auto& entry : m_impl->entries) {
        [entry.link invalidate];
        [entry.link release];
        [entry.target release];
    }
    m_impl->entries.clear();
    m_impl->callback = {};
    m_impl->screenChanged = {};
    m_impl->paused = false;
}

void DisplayFrameClock::setPaused(bool paused) {
    if (!m_impl || m_impl->paused == paused) return;
    m_impl->paused = paused;
    for (const auto& entry : m_impl->entries) {
        entry.link.paused = paused ? YES : NO;
    }
}

void DisplayFrameClock::wake() {
    setPaused(false);
}

bool DisplayFrameClock::isPaused() const {
    return m_impl && m_impl->paused;
}

}

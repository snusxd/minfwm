// Derived from Yabai's sa.m (MIT License, Copyright (c) 2019 Åsmund Vikane).
// Installs /Library/ScriptingAdditions/minfwm.osax from embedded bytes and
// injects the payload into Dock via Mach VM/thread primitives.

#include "SALoader.hpp"
#include "common.h"
#include "sa_embedded.h"
#include "../common/UniqueFd.hpp"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pwd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <array>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

namespace minfwm::sa {
namespace {

constexpr const char* kInfoPlistTemplate =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
    "<plist version=\"1.0\">\n"
    "<dict>\n"
    "    <key>CFBundleDevelopmentRegion</key>\n"
    "    <string>en</string>\n"
    "    <key>CFBundleExecutable</key>\n"
    "    <string>loader</string>\n"
    "    <key>CFBundleIdentifier</key>\n"
    "    <string>" MINFWM_SA_BUNDLE_ID "</string>\n"
    "    <key>CFBundleInfoDictionaryVersion</key>\n"
    "    <string>6.0</string>\n"
    "    <key>CFBundleName</key>\n"
    "    <string>minfwm</string>\n"
    "    <key>CFBundlePackageType</key>\n"
    "    <string>osax</string>\n"
    "    <key>CFBundleShortVersionString</key>\n"
    "    <string>" MINFWM_SA_VERSION "</string>\n"
    "    <key>CFBundleVersion</key>\n"
    "    <string>" MINFWM_SA_VERSION "</string>\n"
    "    <key>NSHumanReadableCopyright</key>\n"
    "    <string>Copyright (c) 2019 Asmund Vikane; minfwm contributors</string>\n"
    "    <key>OSAXHandlers</key>\n"
    "    <dict/>\n"
    "</dict>\n"
    "</plist>\n";

constexpr const char* kPayloadInfoPlistTemplate =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
    "<plist version=\"1.0\">\n"
    "<dict>\n"
    "    <key>CFBundleDevelopmentRegion</key>\n"
    "    <string>en</string>\n"
    "    <key>CFBundleExecutable</key>\n"
    "    <string>payload</string>\n"
    "    <key>CFBundleIdentifier</key>\n"
    "    <string>" MINFWM_SA_BUNDLE_ID ".payload</string>\n"
    "    <key>CFBundleInfoDictionaryVersion</key>\n"
    "    <string>6.0</string>\n"
    "    <key>CFBundleName</key>\n"
    "    <string>payload</string>\n"
    "    <key>CFBundlePackageType</key>\n"
    "    <string>BNDL</string>\n"
    "    <key>CFBundleShortVersionString</key>\n"
    "    <string>" MINFWM_SA_VERSION "</string>\n"
    "    <key>CFBundleVersion</key>\n"
    "    <string>" MINFWM_SA_VERSION "</string>\n"
    "</dict>\n"
    "</plist>\n";

std::string resolveCurrentUser() {
    const char* user = std::getenv("USER");
    if (user && *user) return user;
    if (struct passwd* pw = getpwuid(getuid()); pw && pw->pw_name) return pw->pw_name;
    NSString* nsUser = NSUserName();
    return nsUser ? std::string(nsUser.UTF8String) : std::string{};
}

pid_t findDockPid(uid_t* outUid = nullptr) {
    NSArray<NSRunningApplication*>* apps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"];
    if (apps.count == 0) return -1;
    pid_t pid = apps.firstObject.processIdentifier;
    if (outUid) {
        struct proc_bsdinfo info{};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)) {
            *outUid = info.pbi_uid;
        }
    }
    return pid;
}

std::string resolveTargetUser(const std::string& targetUser) {
    if (!targetUser.empty()) return targetUser;
    if (const char* sudoUser = std::getenv("SUDO_USER"); sudoUser && *sudoUser && std::strcmp(sudoUser, "root") != 0) {
        return sudoUser;
    }
    uid_t dockUid = static_cast<uid_t>(-1);
    if (findDockPid(&dockUid) > 0 && dockUid != static_cast<uid_t>(-1)) {
        if (struct passwd* pw = getpwuid(dockUid); pw && pw->pw_name) {
            return pw->pw_name;
        }
    }
    return resolveCurrentUser();
}

bool writeFileExact(const std::filesystem::path& path, const void* data, size_t size, mode_t mode) {
    UniqueFd fd(open(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, mode));
    if (!fd) return false;
    const auto* bytes = static_cast<const uint8_t*>(data);
    size_t offset = 0;
    while (offset < size) {
        ssize_t written = write(fd.get(), bytes + offset, size - offset);
        if (written > 0) {
            offset += static_cast<size_t>(written);
            continue;
        }
        if (written < 0 && errno == EINTR) continue;
        return false;
    }
    return fchmod(fd.get(), mode) == 0 && chown(path.c_str(), 0, 0) == 0;
}

void adHocSignFile(const std::filesystem::path& path) {
    NSTask* signTask = [[NSTask alloc] init];
    signTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/codesign"];
    signTask.arguments = @[@"--force", @"--sign", @"-",
                           [NSString stringWithUTF8String:path.c_str()]];
    signTask.standardOutput = [NSPipe pipe];
    signTask.standardError = [NSPipe pipe];
    if ([signTask launchAndReturnError:nil]) {
        [signTask waitUntilExit];
    }
}

bool isBundleUpToDate() {
    NSBundle* bundle = [NSBundle bundleWithPath:@MINFWM_SA_BUNDLE_PATH];
    if (!bundle) return false;
    NSString* bundleId = [bundle objectForInfoDictionaryKey:@"CFBundleIdentifier"];
    NSString* version = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (![bundleId isEqualToString:@MINFWM_SA_BUNDLE_ID] ||
        ![version isEqualToString:@MINFWM_SA_VERSION]) {
        return false;
    }
    std::error_code ec;
    const std::filesystem::path bundleRoot(MINFWM_SA_BUNDLE_PATH);
    return std::filesystem::is_regular_file(bundleRoot / MINFWM_SA_LOADER_REL_PATH, ec) &&
           std::filesystem::is_regular_file(bundleRoot / MINFWM_SA_PAYLOAD_REL_PATH, ec);
}

bool installBundle(std::string& error) {
    std::error_code ec;
    const std::filesystem::path bundleRoot(MINFWM_SA_BUNDLE_PATH);
    const std::filesystem::path stagingRoot("/Library/ScriptingAdditions/.minfwm.osax.staging");
    std::filesystem::remove_all(stagingRoot, ec);

    const std::filesystem::path contentsDir = stagingRoot / "Contents";
    const std::filesystem::path macosDir = contentsDir / "MacOS";
    const std::filesystem::path payloadContents = contentsDir / "Resources/payload.bundle/Contents";
    const std::filesystem::path payloadMacos = payloadContents / "MacOS";

    if (!std::filesystem::create_directories(macosDir, ec) ||
        !std::filesystem::create_directories(payloadMacos, ec)) {
        error = "failed to create staging directories in /Library/ScriptingAdditions";
        return false;
    }

    const std::filesystem::path loaderPath = macosDir / "loader";
    const std::filesystem::path payloadPath = payloadMacos / "payload";
    if (!writeFileExact(contentsDir / "Info.plist", kInfoPlistTemplate, std::strlen(kInfoPlistTemplate), 0644) ||
        !writeFileExact(payloadContents / "Info.plist", kPayloadInfoPlistTemplate, std::strlen(kPayloadInfoPlistTemplate), 0644) ||
        !writeFileExact(loaderPath, minfwm_sa_injector_bytes, minfwm_sa_injector_bytes_len, 0755) ||
        !writeFileExact(payloadPath, minfwm_sa_payload_bytes, minfwm_sa_payload_bytes_len, 0755)) {
        std::filesystem::remove_all(stagingRoot, ec);
        error = "failed to write scripting addition payload files";
        return false;
    }

    // Ad-hoc sign the loader and payload binaries before swapping into place.
    adHocSignFile(loaderPath);
    adHocSignFile(payloadPath);

    std::filesystem::remove_all(bundleRoot, ec);
    std::filesystem::rename(stagingRoot, bundleRoot, ec);
    if (ec) {
        std::filesystem::remove_all(stagingRoot, ec);
        error = "failed to install " MINFWM_SA_BUNDLE_PATH ": " + ec.message();
        return false;
    }
    return true;
}

bool checkHandshake(const std::string& socketPath, uid_t expectedOwner) {
    struct stat info{};
    if (lstat(socketPath.c_str(), &info) != 0) return false;
    if (!S_ISSOCK(info.st_mode) || info.st_uid != expectedOwner || (info.st_mode & 077) != 0) {
        return false;
    }

    UniqueFd fd(socket(AF_UNIX, SOCK_STREAM, 0));
    if (!fd) return false;
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (socketPath.size() >= sizeof(addr.sun_path)) return false;
    std::strncpy(addr.sun_path, socketPath.c_str(), sizeof(addr.sun_path) - 1);
    if (connect(fd.get(), reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) return false;

    const uint8_t pkt[3] = {0x01, 0x00, MINFWM_SA_OP_HANDSHAKE};
    if (send(fd.get(), pkt, sizeof(pkt), MSG_NOSIGNAL) != sizeof(pkt)) return false;

    pollfd pfd{fd.get(), POLLIN, 0};
    if (poll(&pfd, 1, 200) <= 0) return false;

    uint8_t buf[64]{};
    ssize_t n = recv(fd.get(), buf, sizeof(buf), 0);
    if (n < static_cast<ssize_t>(std::strlen(MINFWM_SA_VERSION) + 1 + sizeof(uint32_t))) return false;
    if (std::strcmp(reinterpret_cast<const char*>(buf), MINFWM_SA_VERSION) != 0) return false;

    uint32_t caps = 0;
    std::memcpy(&caps, buf + std::strlen(MINFWM_SA_VERSION) + 1, sizeof(caps));
    return (caps & MINFWM_SA_CAP_ALL) == MINFWM_SA_CAP_ALL;
}

bool injectIntoDock(pid_t dockPid, std::string& error) {
    const std::string loaderPath =
        std::string(MINFWM_SA_BUNDLE_PATH) + "/" + MINFWM_SA_LOADER_REL_PATH;
    const std::string payloadPath =
        std::string(MINFWM_SA_BUNDLE_PATH) + "/" + MINFWM_SA_PAYLOAD_REL_PATH;

    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:loaderPath.c_str()]];
    task.arguments = @[
        [NSString stringWithFormat:@"%d", dockPid],
        [NSString stringWithUTF8String:payloadPath.c_str()]
    ];
    NSPipe* errPipe = [NSPipe pipe];
    task.standardOutput = [NSPipe pipe];
    task.standardError = errPipe;

    NSError* launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
        const char* desc = launchError.localizedDescription.UTF8String;
        error = std::string("failed to launch SA loader (") +
                (desc ? desc : "unknown error") +
                "); on Apple Silicon ensure '-arm64e_preview_abi' is in boot-args";
        return false;
    }

    NSData* errData = [[errPipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationReason == NSTaskTerminationReasonUncaughtSignal) {
        const int sig = task.terminationStatus;
        const char* sigName = strsignal(sig);
        error = "SA loader terminated by signal " + std::to_string(sig) +
                (sigName && *sigName ? std::string(" (") + sigName + ")" : std::string{});
        NSString* errStr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
        NSString* trimmed = [errStr stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.UTF8String && *trimmed.UTF8String) {
            error += std::string(": ") + trimmed.UTF8String;
        }
        return false;
    }
    if (task.terminationStatus != 0) {
        NSString* errStr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
        NSString* trimmed = [errStr stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        const char* text = trimmed.UTF8String;
        error = (text && *text)
            ? std::string(text)
            : ("SA loader exited with status " + std::to_string(task.terminationStatus));
        return false;
    }
    return true;
}

std::string shellSingleQuote(const std::string& value) {
    std::string quoted = "'";
    for (char ch : value) {
        if (ch == '\'') quoted += "'\\''";
        else quoted.push_back(ch);
    }
    quoted.push_back('\'');
    return quoted;
}

std::string selfExecutablePath() {
    if (const char* overridePath = std::getenv("MINFWM_SA_BINARY"); overridePath && *overridePath) {
        return overridePath;
    }
    std::array<char, PATH_MAX> exeBuf{};
    uint32_t size = static_cast<uint32_t>(exeBuf.size());
    if (_NSGetExecutablePath(exeBuf.data(), &size) != 0) return {};
    std::array<char, PATH_MAX> resolved{};
    if (!realpath(exeBuf.data(), resolved.data())) return {};
    return resolved.data();
}

} // namespace

std::string defaultSocketPath(const std::string& user) {
    const std::string effective = user.empty() ? resolveCurrentUser() : user;
    if (effective.empty()) return {};
    return std::string("/tmp/minfwm-sa_") + effective + ".socket";
}

LoadResult installAndLoad(const std::string& targetUser) {
    if (geteuid() != 0) {
        return {false, "minfwm load-sa requires root privileges"};
    }

    const std::string user = resolveTargetUser(targetUser);
    if (user.empty()) {
        return {false, "could not determine target user for scripting addition socket"};
    }

    struct passwd* pw = getpwnam(user.c_str());
    if (!pw) {
        return {false, "unknown target user: " + user};
    }

    const std::string socketPath = defaultSocketPath(user);
    if (isBundleUpToDate() && checkHandshake(socketPath, pw->pw_uid)) {
        return {true, "minfwm-sa v" MINFWM_SA_VERSION " is already loaded"};
    }

    std::string error;
    if (!installBundle(error)) {
        return {false, error};
    }

    uid_t dockUid = static_cast<uid_t>(-1);
    pid_t dockPid = findDockPid(&dockUid);
    if (dockPid <= 0) {
        return {false, "Dock process not found"};
    }

    // Ensure payload sees the target user's USER env if needed, though Dock already runs as that user.
    if (!injectIntoDock(dockPid, error)) {
        return {false, error};
    }

    for (int attempt = 0; attempt < 20; ++attempt) {
        if (checkHandshake(socketPath, pw->pw_uid)) {
            return {true, "minfwm-sa v" MINFWM_SA_VERSION " loaded"};
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }

    return {false, "injected into Dock, but " + socketPath + " did not respond to handshake"};
}

LoadResult requestAdministratorLoad() {
    const std::string exePath = selfExecutablePath();
    if (exePath.empty() || access(exePath.c_str(), X_OK) != 0) {
        return {false, "could not locate minfwm executable for administrator load"};
    }
    const std::string user = resolveCurrentUser();
    if (user.empty()) {
        return {false, "could not determine current username"};
    }

    const std::string shellCmd =
        shellSingleQuote(exePath) + " load-sa --user " + shellSingleQuote(user);

    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = @[
        @"-e",
        @"on run argv\ndo shell script (item 1 of argv) with administrator privileges\nend run",
        [NSString stringWithUTF8String:shellCmd.c_str()]
    ];
    NSPipe* outputPipe = [NSPipe pipe];
    task.standardOutput = outputPipe;
    task.standardError = outputPipe;
    NSError* launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
        const char* desc = launchError.localizedDescription.UTF8String;
        return {false, std::string("could not show administrator authorization prompt: ") +
                           (desc ? desc : "unknown launch error")};
    }

    NSData* data = [[outputPipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    NSString* output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    const char* text = output.UTF8String;
    if (task.terminationStatus != 0) {
        return {false, std::string("administrator load-sa failed") +
                           (text && *text ? std::string(": ") + text : std::string{})};
    }
    return {true, text && *text ? std::string(text) : std::string("minfwm-sa loaded")};
}

} // namespace minfwm::sa

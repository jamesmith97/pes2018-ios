#pragma once
// Installing straight from a download link: the disc image stays on the web
// server and the installer reads the parts it needs with HTTP range requests
// (launcher/disc.h, RandomAccess), so the 8.7 GB image is never stored.
#import <Foundation/Foundation.h>
#include "../../launcher/disc.h"
#include <atomic>
#include <cstdint>
#include <memory>
#include <string>

namespace ios::remote
{
    // Asks the server for the first byte of `url` with these headers (the
    // cookies, referrer and user agent the download page used). True when it
    // answers with that byte and the whole size, which a range reader needs;
    // false with a reason for the log when it does not.
    bool Probe(NSURL* url, NSDictionary<NSString*, NSString*>* headers, uint64_t& size, std::string& why);

    // Remembers the link under a short name the installer is given instead
    // of the URL ("remote:1"), so links with tokens stay out of the log.
    std::string Register(NSURL* url, NSDictionary<NSString*, NSString*>* headers, uint64_t size);

    // Reads a probed link in ranges, fetching ahead (install/unzip.h unpacks from it).
    std::unique_ptr<install::RandomAccess> Reader(NSURL* url, NSDictionary<NSString*, NSString*>* headers, uint64_t size);

    // Hands install::Source::Open the reader for such names. Once, at start.
    void Install();

    // Downloads the whole of `url` to `destPath` using up to eight parallel
    // HTTP range requests, to saturate a per-connection-throttled host (the
    // patch store). `headers` are the download page's cookies/referrer/agent.
    // `progress` (may be nil) is called from worker threads with bytes received
    // so far and the total. `cancel` (may be null) is polled; setting it stops
    // the download and deletes the partial file. Returns true on success; on
    // false sets `why` -- including when the server does not support ranges, so
    // the caller can fall back to a plain single-stream download.
    bool DownloadToFile(NSURL* url, NSDictionary<NSString*, NSString*>* headers,
                        NSString* destPath, std::atomic<bool>* cancel,
                        void (^progress)(uint64_t received, uint64_t total),
                        std::string& why);
}

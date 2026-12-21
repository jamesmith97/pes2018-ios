#pragma once
// The launcher's language (Settings > การแสดงผล > ภาษา / Language, NSUserDefaults
// app_language "th" or "en"). The launcher is written in Thai: every Thai string
// literal in app.mm, chat.mm, donate.mm and download.mm goes through PESTr(), which
// gives the English text from lang.mm when English is chosen and the Thai otherwise.
// A string with no English entry stays Thai.
#import <Foundation/Foundation.h>

bool PESEnglish();
NSString* PESTr(NSString* thai);

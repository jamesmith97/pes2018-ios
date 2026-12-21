#pragma once
// Cloud saves through the stats worker (POST /save/part, /save/done; GET /save/info,
// /save/part). Everything in Documents/saves (but .bak copies) is packed into one
// blob and sent in 1.5 MB parts under a 12-character save code this phone makes
// and keeps (NSUserDefaults cloud_save_code). The code is the only key: typing it
// on another phone restores the same save there.
#import <UIKit/UIKit.h>

// The ☁️ menu: back up now, restore, restore with another code, copy the code.
// The caller makes sure the game is not running.
void PESCloudSaveMenu(UIViewController* host, NSString* server, NSString* savesFolder);

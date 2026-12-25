#pragma once
// Crash and log reports to the stats worker (POST /crash, tools/stats-worker).
//
// A crash is noticed on the next launch: while a game runs in the foreground the
// app keeps NSUserDefaults game_session = YES (cleared when it goes to the
// background or the run ends). If the app starts with it still set, the game
// died in front of the player (a crash, a kill or a force-quit after a hang):
// the last log is kept as Logs/crash-last.log before the new run overwrites
// pes18.log, and the launcher asks whether to send it.
#import <UIKit/UIKit.h>

void PESReportsAtLaunch(NSString* logsFolder);       // before the log file is opened
void PESReportsGameRunning(bool running);
// Asks about a crash from the last run, once. server = the stats worker.
void PESReportsOfferCrash(UIViewController* host, NSString* server);
// The bug button's form: a message and up to 3 pictures, sent with the log, the phone's model and iOS.
void PESReportsShowForm(UIViewController* host, NSString* server);

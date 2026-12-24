# Notifications

Each section names the document it belongs in.

## User guide

Beacon sends a macOS notification when something about your connection is worth knowing. Notifications make no sound.

| Notification | When it comes |
| --- | --- |
| **No internet connection** | No website has loaded for about half a minute. The text names the likely cause: Wi-Fi, the router, the provider or DNS. |
| **No network connection** | The Mac lost its network and has not found another one. |
| **Login needed** | The network has asked for a login for two minutes. |
| **Back online** | The internet has worked again for 20 seconds after one of the three above. The text says how long it was down. |
| **Connection keeps dropping** | The connection was lost four times within two hours. |
| **Weak Wi-Fi signal** | Wi-Fi carries your traffic and the signal was Weak for five minutes. |

News about the connection replaces the news before it, so Notification Center shows only the latest state. Click a notification to open the history window.

Beacon would rather say too little than too much:

- Switching Wi-Fi off, closing the lid and changing networks are not outages.
- A slow connection is not an outage. The menu shows it.
- When the connection dropped before in the last two hours, the next outage must last longer before you hear about it: 3 minutes after one drop and up to 24 minutes after four.
- A weak spot gives one notification, even if you sit there all day.
- There are at most four notifications an hour. Only a **Back online** can come on top of that.

**Options → Show notifications** turns all of them off. **Options → Show weak Wi-Fi notifications** turns off only that kind. What happens while they are off is not reported later.

macOS asks once whether Beacon may send notifications. If you said no, the menu shows **Notifications are blocked in System Settings**. Click it to open the right page.

## How Beacon works

### Is the internet down

A diagnosis names the place of a fault. The fault can also be a slow or lossy connection, so the diagnosis alone cannot tell an outage. The health report can.

| What Beacon knows | Internet |
| --- | --- |
| The health report says that the internet is reachable, however slow | Works |
| The health report has confirmed an [outage](HOW-IT-WORKS.md#connection-health) | Down |
| The last round of website checks failed and is not confirmed yet | Not known |
| There is no network, and there was one since the start or the last wake | Down |
| There is no network, and there was none before | Not known |
| There is a login page and no health report | Down |
| There is a login page, but websites load | Works. Some networks only block the check for the login page. |
| There is no report, for example just after a change of network | Not known |

Time in which nothing is known counts neither towards an outage nor towards a recovery.

### Outage and recovery

The health tracker needs 10 to 35 seconds to confirm an outage, and a little longer on battery. After that the outage must last another 15 seconds. A login page must last 2 minutes, because macOS opens its own window for it.

An outage is over when the internet has worked for 20 seconds. This is longer than one round of website checks. In a shorter time, answered pings could look like a recovery while no website opens.

The length of an outage runs from its first to its last sign. The text says “at least” when Beacon did not see all of it, for example because the Mac slept. Such a length is rounded down.

Only an outage that was announced gets a **Back online**.

### Repeated drops

A drop is a network link that was lost and came back, or an outage that ended. Drops count for 2 hours. They make the next outage wait longer:

| Drops in the last 2 hours | An outage must last |
| --- | --- |
| 0 | 15 seconds, or 2 minutes for a login page |
| 1 | 3 minutes |
| 2 | 6 minutes |
| 3 | 12 minutes |
| 4 or more | 24 minutes |

Without this rule a bad connection reaches the hourly limit all day, which makes 96 notifications. With it, simulated days with outages of 1 to 10 minutes and at most half an hour between them gave 3 to 7.

The fourth drop gives one **Connection keeps dropping**. It says how often the connection was lost and in what time. It names the weak signal as the likely cause if Wi-Fi is in use and Weak at that moment. It does not come during an announced outage, because then the user waits for the end. The next one needs 2 hours without a drop, and 8 hours since the last one.

Moving to another network is not a drop. Beacon can only see that by the network name, which needs Location access.

### Weak Wi-Fi

Time with a Weak signal counts up, and time with a better signal counts down. The notification comes at 5 minutes. A signal that moves around the limit therefore stays quiet.

- The time counts only while Wi-Fi carries the traffic, also below a VPN.
- An outage, sleep or a cable starts the count again.
- The next notification needs 5 minutes more of Good or Excellent than of Weak signal, and 8 hours since the last one. Fair is not enough.
- An outage that is blamed on Wi-Fi, or a **Connection keeps dropping** that names the signal, already told the user. It counts as this notification.
- The text says whether the signal is weak or the noise is too strong.

### When Beacon waits

- **Start, wake and change of network.** Beacon sends no outage and no weak signal for 30 seconds. Failures from the old network do not count for the new one. Once an outage is a minute old, further changes no longer add to the wait. Otherwise a connection that keeps changing and never works would stay quiet.
- **Sleep.** A sleeping Mac wakes for short background work without saying so. Beacon sends nothing until macOS reports the wake. If that report never comes, Beacon goes on after 10 minutes without a gap. After a wake it starts again from what it sees then. It keeps only an announced outage, a weak spot that it already told and the drops of the last 2 hours.
- **Wi-Fi switched off.** Beacon forgets a loss of the network when the radio is off, even if the radio went off a moment before or after the link. A Mac that used a cable for at least 30 seconds is different: there the cable is what got lost.
- **Gaps and clock changes.** Time comes from the clock of the Mac. When two updates are more than 30 seconds apart, nobody watched the time in between. It counts as 30 seconds, and Beacon waits as after a change of network. A clock that was set back counts as no time.
- **Limit.** After four notifications within an hour, only a **Back online** is sent. A problem that is still there when the limit ends is sent then.

### Known limits

- An outage that outlasts the wait is announced each time, also when that goes on all day. 20 minutes down and 20 minutes up give three notifications an hour.
- After a restart Beacon does not know that it announced an outage. It announces the outage again if it still lasts. If the internet is back by then, there is no **Back online**.
- The website checks bypass proxies. A network where only a proxy reaches the internet looks like an outage.
- Without Location access, four moves between networks within 2 hours look like four drops.

## Architecture

- `AlertPolicy` decides. It is a value type without a timer, a clock or any access to macOS. It gets measurements with a date and returns the alerts to send, so tests can play a whole day in milliseconds.
- `BeaconAlert` holds the text. Its `identifier` is the same for all news about the connection, and macOS replaces a notification with the same identifier. Weak Wi-Fi has its own.
- `AlertSettings` reads and writes the two choices in `UserDefaults`. Nothing stored means on.
- `Notifier` is the only file that uses the UserNotifications framework. It holds no rules.

`AlertPolicy.update` runs with every tick, also while notifications are off. It then knows what is going on, and drops an alert at the moment it is due. Turning notifications on again cannot replay it.

The policy must get the same health report as the fault finder. Then the cause in the text and the outage belong together.

### Notifications in a menu bar app

| Topic | What Beacon does |
| --- | --- |
| No app bundle | `UNUserNotificationCenter.current()` [ends the process](https://developer.apple.com/forums/thread/724249) in a command line tool or a test runner. `Notifier` asks for it only in an `.app` with an identifier, and otherwise does nothing. |
| Signature | [Apple's guide](https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications) names no entitlement and no `Info.plist` key for local notifications. An ad hoc signature is enough for other apps. |
| Permission | macOS asks at the first request and [never again](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/requestauthorization(options:completionhandler:)). It does not report a later change, so the menu calls `refreshPermission()` when it opens. |
| Click | The [delegate](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/delegate) must be set before the app has finished launching. macOS keeps only a weak reference to it. |
| Beacon in front | macOS shows nothing unless the delegate asks for it, so `Notifier` does. |
| System Settings | Apple does not document the address of an app's notification page. If a later macOS changes it, another page opens. |

## Logs

`Beacon.log` gets these lines in the category `alert`:

| Line | Meaning |
| --- | --- |
| `notification permission: allowed` | The answer of macOS at launch, and each change that Beacon sees. Also `notAsked` and `blocked`. |
| `notification permission not given: …` | The request for permission failed. The reason is from macOS. |
| `outage: The router does not answer. …` | A notification was handed to macOS. The other kinds are `recovery`, `unstable` and `weakWiFi`. |
| `outage not shown: …` | macOS refused it, for example because the user blocks notifications. |

The lines contain no network names.

## Development

Row for the configuration table:

| Type | Contents |
| --- | --- |
| `AlertConfig` (in `Monitoring/alertpolicy.swift`) | Waiting times, repeat times and the hourly limit for notifications. |

`AlertPolicyTests` plays written timelines and compares the full list of alerts with their times. When you change a rule, add the timeline that shows why.

These need a real Mac:

1. Start Beacon from Applications. macOS should ask about notifications. Allow them. `Beacon.log` should say `notification permission: allowed`.
2. Unplug the internet side of the router. One **No internet connection** should come within a minute. Plug it in again. **Back online** should take its place in Notification Center.
3. Switch Wi-Fi off for a minute, then close the lid for ten. Nothing should come, also after opening it.
4. Click a notification while Beacon runs, and one after quitting Beacon. The history window should open both times.
5. Block Beacon under **System Settings → Notifications** and open the menu. The row about it should appear, and a click should open that page.
6. Build the app again with an ad hoc signature and start it. Check whether macOS still knows the permission.

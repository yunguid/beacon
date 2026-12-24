# History window

Each section names the document it belongs in.

## User guide, "History"

Choose **History…** in the menu to see how your connection was in the last hour, day or week.

| Number | Meaning |
| --- | --- |
| **Online** | Share of the measured time without an outage. It is rounded down, so 100% means that there was none. |
| **Outages** | How many there were, and how long they lasted together |
| **Median latency** | Half of the time the latency was lower, half of the time it was higher |
| **Weakest signal** | The lowest reading and its rating |
| **Roams** | How often the Mac moved to another access point of the same network |

The line below says how much of the time was measured. Beacon cannot measure while the Mac sleeps or while the app is closed. That time counts as neither online nor offline.

The charts for signal, latency and packet loss share one time axis.

- A line breaks where nothing was measured.
- The light band below the signal line ends at the weakest reading. The dashed lines are the lower limits for **Excellent**, **Good** and **Fair**.
- An outage is shaded and has a red bar on top. A very short one is drawn wider than it was, so that you can see it in a week.
- A thin upright line is a roam. A dotted one is a change of network.
- Move the pointer over the charts to read all values of one moment.

Below the charts are the 20 newest events, newest first. **End not recorded** means that Beacon was not running when the outage ended. Then only the time that was measured counts.

Close the window with Command-W. Beacon remembers its size and place.

## How Beacon works, "History window"

### What it reads

| Range | Points at most | One point covers | New picture every |
| --- | --- | --- | --- |
| Last hour | 240 | 15 seconds | 30 seconds |
| Last day | 288 | 5 minutes | 2 minutes |
| Last week | 336 | 30 minutes | 10 minutes |

Points get longer when a range has very many gaps and outages. While the window is minimized, covered or on another desktop, it reads nothing. When it can be seen again, it reads at once if its picture is older than the interval. A failed read is tried again after 30 seconds.

### Online, offline and not measured

- **Measured** is time with a value for latency, loss or health. Wi-Fi values alone do not tell whether the internet worked.
- **Offline** is the measured time from the start to the end of an outage. Only outage events can make time offline. A poor connection is not an outage, even if its health is 0.
- **Online** is the rest of the measured time.

The newest readings are not stored yet, and a point rarely begins exactly with the range. So up to a minute without readings at either end of the range does not count as a gap.

The median latency weighs each point by its length. The weakest signal is the lowest single reading and not the lowest average.

### Outages without a start or an end

An outage can begin before the range. If the range begins with bad readings, or if the first outage event in it is an end, the window looks up to 30 days back for the start. Only the part inside the range counts.

The end of an outage is missing while the outage goes on. It also stays missing if Beacon was closed or the Mac was switched off before the end. The readings tell these cases apart:

- A reading shows the outage if no ping was answered or if health is 0. Health below 50 is enough in the first minute, because the score needs a moment to fall.
- Good readings in the first minute do not end the outage, because it takes some seconds to confirm one.
- Any other reading ends it. The outage then lasted until the last bad reading, and its row says **End not recorded**.
- If the newest reading shows the outage and is at most a minute old, the row says **Still going**.

When Beacon is opened again in an outage, it records a new start. Both are one outage if less than a minute in between was not measured. Otherwise nobody knows what happened in the pause, and the window shows two.

### Lines and pointer

A line breaks when a value is nil, or when more than half of a usual point is missing between two points. Each point is drawn level, and the line crosses to the next one over half of the shorter of the two. So a short outage beside half-hour points stays as narrow as it was.

The pointer picks the nearest point within 0.8% of the range. In a gap it shows **Not measured** and never borrows a value.

## Architecture

**UI**

- `HistoryModel` turns the points and events of one range into everything that the window shows: lines, axis ranges, outages, markers, numbers and texts. It is a value type and imports only Foundation, so tests cover it. `HistoryModel.read` asks `HistoryReading` for one range.
- `HistoryFeed` decides when to read. It runs one read at a time on its own queue and drops a result for a range that is no longer selected. So an old result never replaces a newer one.
- `HistoryWindowController` owns the window. `HistoryView` and the smaller views in `historywindow.swift` only draw what the model says.

`HistoryWindowController(history:)` and `show()` belong to the main thread. `show()` opens the window or brings the open one to the front.

### No cost while closed

The window, its views, the data and the timer exist only while the window is open. The controller keeps only the reference to the history. While the window is open but hidden, there is no timer either.

The timer uses the wall clock, so a window that stayed open is read soon after the Mac wakes. It has a leeway of 10%, which lets macOS combine it with other wakes.

### Window of an app without a Dock icon

- Beacon is not the active app when its menu closes. `NSApp.activate()` alone may leave the window behind the active app, so the controller uses `activate(ignoringOtherApps:)` and `orderFrontRegardless()`.
- There is no main menu that would handle Command-W. The window handles it in `performKeyEquivalent(with:)`.
- The window opens on the current desktop, also beside an app in full screen.

### Charts

- **Own axis labels.** The charts hide the axes of Swift Charts. Labels of different width would move the plots, and one time would no longer stand at the same place in all three.
- **One pointer for all charts.** The rule is drawn above the plots and not in them. A move of the pointer therefore does not draw the charts again.
- **Not by color alone.** Red shade is too pale for some eyes, so each outage also has a solid bar. Roams and network changes differ in their dashes. All values are also text, and VoiceOver reads the numbers, the lines and the events.
- **Unique identifiers.** Swift Charts on macOS 27 can [lose lines](https://developer.apple.com/forums/thread/848280) when points of different lines share an identifier. So each point has its own in the whole chart.
- **No conditions inside a `Chart`.** Apps built with an early macOS 27 SDK [could crash](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes) on them. The model gives an empty list instead.

## Development, "Configuration"

`HistoryWindowConfig` in `UI/historymodel.swift` holds the ranges, their point counts and intervals, and the limits for gaps, outages and small marks. Its instance is `Configuration.historyWindow`.

## Development, "Tests"

`HistoryModelTests.swift` covers the model and the feed without a screen. `HistoryWindowTests` in the same file opens the real window with readings, without any and with an error, draws it in three sizes and closes it. It runs only on a Mac.

Check these by hand after a change to `historywindow.swift`:

1. Open the window from the menu while another app is active. It must be in front and take the keyboard. Command-W must close it.
2. Move the pointer over the charts. The rule must stand at the same time in all three, on a bend of the lines.
3. Compare light and dark mode, a small and a large window.
4. Close the window. In Activity Monitor, Beacon must use no more CPU than before.

# Run the Haneda walk

Double-click `Scripts/start-haneda-walk.command` in Finder. The launcher starts both local drivers, builds AirBorder, and opens **Device Hub** on Xcode 27 or **Simulator** on older Xcode. Select **AirBorder Haneda Walk** in Device Hub's sidebar if another device is selected. This dedicated iPhone simulator runs the app. The first build takes longer; later launches reuse the build directory. Keep the launcher window open while using the app.

You need a Mac with Xcode and an installed iOS simulator runtime, plus Python 3. The published Haneda map image needs an internet connection when it is first loaded. No API key, paid service, or AI model is required.

## Controls

Type a number in the launcher window and press Return:

| Control | Effect |
| --- | --- |
| 1 | Walk continuously along the current route |
| 2 | Pause at the current position |
| 3 | Advance to the next recorded position |
| 4 | Change the flight's assigned gate to 108A |
| 5 | Change the assigned gate back to 105 |
| 6 | Close the junction passage |
| 7 | Reopen the passage |
| 8 | Reset the driver to the beginning and restore Gate 105 |
| 9 | Show the current gate, progress and whether walking is paused |
| Q | Stop both drivers and close the launcher |

Switch between **Map** and **Camera** in the iPhone app. Both use the same position and heading. After choosing Gate 108A in the launcher, tap **View route** in the app's gate-change alert. The route changes from the passenger's current position; the Camera view turns with the driver heading. For a repeat walkthrough, use 8, then 1. The app remains installed after quitting; start the launcher again to reconnect its drivers.

## Preview the route in the app

In **Camera**, tap **Preview route** to look ahead along the available mapped gate or café route. **Pause** holds the viewing position; **Play** continues. The circular arrow restarts from where that preview began, and **Exit preview** returns to the latest actual position. The **Route preview** badge stays visible while looking ahead. At the end, Play starts the preview again.

The preview has its own viewing cursor. It does not move the driver's passenger, finish a stop, confirm a checkpoint, change saved stops or record gate arrival. Actual driver updates can continue while previewing; exiting returns to their latest confirmed position. A gate reassignment, changed route or lost position closes the old preview. Switching to Map, leaving Route or backgrounding the app also closes it. The button is offered only when a confirmed position and a remaining mapped route are available.

The driver supplies time-stamped position, floor and heading readings, while a second driver supplies flight changes. The app polls those inputs and updates the moving map and RealityKit scene. Movement is continuous between recorded coordinates, with intentional pauses at readings that need floor confirmation. This is a local simulation, not positioning from the Mac or iPhone's physical location. The scene uses Haneda's published map and referenced terminal features, with illustrative interior geometry described in [the scene sources](HanedaSceneReferences.md).

## Troubleshooting

- If the app is stationary, use 1 and check 9. A deliberately unconfirmed floor must be confirmed before route progression; 3 advances the driver to the next reading.
- To start from scratch, quit and double-click the launcher again. It resets only this dedicated simulator's AirBorder state.
- If setup fails, the launcher prints the exact log folder under `~/Library/Logs/AirBorder Walk/`. It stops only the driver processes it started.
- If the map image cannot load, restore the Mac's internet connection and relaunch. The position driver itself runs locally.
- Xcode 27 uses Device Hub instead of a separate Simulator app. The launcher detects this automatically. If a different iPhone is visible, select **AirBorder Haneda Walk** in the sidebar; its running screen appears in the center.

For a command-line launch, run `python3 Scripts/haneda-walk.py`. For driver-only verification, run `python3 Scripts/haneda-walk.py --check-drivers`. Advanced options include `--device`, `--derived-data` and `--skip-build`; ordinary use does not require them.

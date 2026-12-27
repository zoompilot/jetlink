Jetlink for Windows: the comma's big driving model on this PC, over USB
=======================================================================

You need Windows 11, 64-bit, an NVIDIA graphics card (RTX 20 series or newer)
with driver 580 or newer, a USB 3 port, and 5 GB of free disk space.

This is a test version, and it is not signed. If Windows or the PC's security
software refuses it, stop and ask who manages the PC.

1. INSTALL

   Open Jetlink-Setup.exe and click Install. No administrator is needed.
   Jetlink starts at the end. Later it is in the Start menu.

   At its first start it downloads the driving model and NVIDIA's files, more
   than 1 GB, and prepares the model for your graphics card. That takes some
   minutes. Use a network without a data limit.

2. THE USB DRIVER (once, needs an administrator)

   Plug the comma in, parked, with Settings > Models > Jetlink on USB. Get
   Zadig from https://zadig.akeo.ie. Options > List All Devices, choose
   "jetlink", check that USB ID says 1209 0001, choose WinUSB, Install Driver.
   To undo it: Device Manager, the jetlink device, Uninstall device, and tick
   the box that deletes the driver.

3. USE

   The icon is in the taskbar's corner:
      yellow   starting, loading the model, or waiting for the comma
      green    frames arrive and are on time
      red      a problem; the menu says which (right-click)
   No driver, or another program using the comma: red, "The comma cannot be
   opened". For any other problem, Open log in the menu says more.

   Windows' firewall may ask about jetlink-server the first time. Cancel is
   right: the status page then opens on this PC only, and USB does not need it.

   Use the charger and leave the lid open. Quit from the menu.

4. UPDATE OR REMOVE

   Update: open the newer Jetlink-Setup.exe and click Install. It quits
   Jetlink first, so do it parked. Your models and settings stay.
   Remove: Windows Settings > Apps > Installed apps > Jetlink > Uninstall. It
   asks if the downloads must go too. The settings and the log stay in
   %LOCALAPPDATA%\Jetlink; you can delete that folder.

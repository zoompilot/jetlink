Jetlink for Windows: the comma's big driving model on this PC, over USB
=======================================================================

You need Windows 11, 64-bit, an NVIDIA graphics card (RTX 20 series or newer)
with driver 580 or newer, a USB 3 port, and 5 GB of free disk space.

This is driver assistance, not self-driving. Watch the road and be ready to
take over at all times.

The program is not signed. If Windows or the PC's security software refuses it,
stop and ask who manages the PC.

1. INSTALL

   Open Jetlink-Setup.exe and click Install. No administrator is needed.
   Jetlink starts at the end. Later it is in the Start menu.

   At its first start Jetlink opens a small window and does this by itself:
      - it checks Windows, the NVIDIA driver and the disk
      - it downloads TensorRT for your graphics card from NVIDIA (0.3 to 0.5 GB)
      - it downloads the driving model (0.8 GB)
      - it prepares the model on the graphics card (some minutes)
   Use a network without a data limit. If a TensorRT download stops, Try again
   goes on where it stopped. A model download begins again. Later starts need no
   internet and open no window.

   If you have an older Jetlink folder, use the button "Copy from an older
   Jetlink folder" in that window. It copies the models. The older folder stays
   as it is.

   Everything it downloads, the settings and the log are in
   %LOCALAPPDATA%\Jetlink. NVIDIA's license is there too, beside its files:
   tensorrt\11.3.0.99\LICENSE.txt. An update does not download them again.

2. THE USB DRIVER (once)

   Park, check that Jetlink is on in the comma's settings, and plug the comma in.
   If the cable was in when the comma started, unplug it and plug it in again.
   The driver, WinUSB, is a part of Windows. A comma with a new version gets it by
   itself in some seconds, with no administrator. For an older one Jetlink opens
   a window:
      - If your company uses a tool to get administrator rights, get them now.
      - Click Install driver, and approve the prompt of Windows.
   Later closes the window. It comes back at the next start or update of Jetlink,
   or with a right-click on the icon, Install USB driver.
   If the PC refuses it, ask who manages the PC. A driver that Zadig installed
   works too and stays.
   To undo it: Device Manager, the jetlink device, Uninstall device.

3. A NETWORK CABLE INSTEAD OF USB

   New in 0.11.2.2, and not yet tested with a real comma and cable.

   For a comma whose USB port is taken. It needs a USB hub with an Ethernet port
   at the comma, a network port or a USB Ethernet adapter at the PC (both 1 Gbit/s
   or faster), a network cable between the two, and software on the comma that
   takes Jetlink over a network cable.
      - Plug it in. There is nothing to set, no USB driver and no administrator.
      - The PC gives itself an address on that cable. The first time this can take
        a minute. Leave the adapter's address on automatic (DHCP).
      - Jetlink looks for the comma at 169.254.60.1, port 5599, all the time. The PC
        makes the connection, so Windows' firewall needs no rule for it.
      - The icon then says "over network cable".
   Use the cable or USB, not both. With both, the first one keeps the link.
   With a Wi-Fi network at the same time, the internet stays on the Wi-Fi.

4. USE

   The icon is in the taskbar's corner:
      yellow   starting, loading the model, or waiting for the comma
      green    frames arrive and are on time
      red      a problem; the menu says which (right-click)
   No driver, or another program using the comma: red, "The comma cannot be
   opened". For any other problem, Open log in the menu says more.

   Windows' firewall may ask about jetlink-server the first time. Cancel is
   right: the status page then opens on this PC only, and the comma does not need
   it, over USB or a network cable.

   Use the charger and leave the lid open. Quit from the menu.
   The log is %LOCALAPPDATA%\Jetlink\tray.log. With the older part, tray.old.log,
   it never needs more than 1 MB.

5. UPDATE OR REMOVE

   Update: open the newer Jetlink-Setup.exe and click Install. It quits
   Jetlink first, so do it parked. Your models and settings stay.
   Remove: Windows Settings > Apps > Installed apps > Jetlink > Uninstall. It
   asks if the downloads must go too. The settings and the log stay in
   %LOCALAPPDATA%\Jetlink; you can delete that folder.

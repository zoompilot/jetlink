// jetlink-usb-driver.exe: Windows' own WinUSB driver for the comma's USB link.
//
//   jetlink-usb-driver.exe            looks, and changes nothing
//   jetlink-usb-driver.exe --install  binds the driver; needs an administrator
//
// The exit code is the answer: 0 for "the link can be opened", one of the codes
// below, or Windows' error number. The tray app starts --install with the
// administrator prompt, so it takes no names, no paths and no commands: what it
// changes is fixed here, the one device 1209:0001 with the interface FF/FF/FF
// that calls itself "jetlink". It writes no file and nothing of any user.
//
// It selects the entry "WinUsb Device" of Windows' own winusb.inf, which is
// signed by Microsoft, as a person does in Device Manager with "Let me pick"
// (Microsoft's page "WinUSB (Winusb.sys) Installation", by selecting the driver).
// A comma whose version answers the Microsoft OS descriptor requests needs none
// of this: Windows binds the same driver by itself.
#ifndef UNICODE
#define UNICODE  // DiInstallDevice takes the W structures only
#endif
#include <windows.h>

#include <cfgmgr32.h>
#include <devpropdef.h>
#include <newdev.h>
#include <setupapi.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "jl_winusb.h"

// JetlinkTray.cs has the same numbers (UsbDriver.Code).
enum {
  READY = 0,
  NO_COMMA = 0x4A4C0001,
  NO_DRIVER = 0x4A4C0002,     // no driver, another one, or WinUSB without the GUID
  CANNOT_OPEN = 0x4A4C0003,   // WinUSB is there, but Windows gives no way to open the link
  NOT_ADMIN = 0x4A4C0004,
  NO_WINUSB_INF = 0x4A4C0005, // this Windows has no such entry
  RESTART = 0x4A4C0006,
};

// The one the comma's descriptors name (jetlink/transport/ffs.py). Any would do.
static const wchar_t LINK_GUID[] = L"{3C6E7B52-9D1F-4A8B-B0E4-5F27A1C9D683}";
// "Universal Serial Bus devices", the setup class of winusb.inf.
static const wchar_t USB_DEVICE_CLASS[] = L"{88BAE032-5A81-49F0-BC3D-A4FF138216D6}";
static const DEVPROPKEY PRODUCT_NAME = {{0x540b947e, 0x8b40, 0x45bc, {0xa8, 0xa2, 0x6a, 0x0b, 0x89, 0x4c, 0xbd, 0xa2}}, 4};  // DEVPKEY_Device_BusReportedDeviceDesc

// --- the check -----------------------------------------------------------

// 1209:0001 is a test number that anybody may use.
static bool is_jetlink(char *instance) {
  DEVINST node;
  wchar_t name[128] = L"";
  DEVPROPTYPE type = 0;  // DEVPROP_TYPE_EMPTY
  ULONG size = sizeof name - sizeof *name;
  CONFIGRET result = CM_Locate_DevNodeA(&node, instance, CM_LOCATE_DEVNODE_NORMAL);
  if (result == CR_SUCCESS) result = CM_Get_DevNode_PropertyW(node, &PRODUCT_NAME, &type, (BYTE *)name, &size, 0);
  if (result == CR_SUCCESS && type == DEVPROP_TYPE_STRING && _wcsicmp(name, L"jetlink") == 0) return true;
  printf("%s is not the comma: its name is \"%ls\" (result %lu)\n", instance, name, result);
  return false;
}

// `link` is the comma's node unless the answer is NO_COMMA or an error.
static DWORD look(jl_winusb_device *link) {
  jl_winusb_device found[8];
  jl_winusb_error err;
  int count = jl_winusb_find(found, 8, &err);
  if (count < 0) {
    printf("%s\n", err.text);
    return err.code ? err.code : ERROR_GEN_FAILURE;
  }
  bool there = false;
  for (int i = 0; i < count; i++) {
    if (!found[i].link || !is_jetlink(found[i].instance)) continue;
    if (!there || found[i].path[0]) *link = found[i];
    there = true;
  }
  if (!there) return NO_COMMA;
  printf("%s, driver: %s, problem code: %u, error: %u\n", link->instance, link->service[0] ? link->service : "none", link->problem, link->path_error);
  if (link->path[0]) return READY;
  if (_stricmp(link->service, "WinUSB") != 0 || link->path_error == ERROR_FILE_NOT_FOUND) return NO_DRIVER;
  return CANNOT_OPEN;
}

// --- the installation ----------------------------------------------------

static bool is_admin(void) {
  BYTE sid[SECURITY_MAX_SID_SIZE];
  DWORD size = sizeof sid;
  BOOL member = FALSE;
  return CreateWellKnownSid(WinBuiltinAdministratorsSid, NULL, sid, &size) && CheckTokenMembership(NULL, sid, &member) && member;
}

// Before the driver starts, or it registers no interface. A GUID that is there stays.
static DWORD put_guid(HDEVINFO set, SP_DEVINFO_DATA *node) {
  HKEY key = SetupDiCreateDevRegKeyW(set, node, DICS_FLAG_GLOBAL, 0, DIREG_DEV, NULL, NULL);  // opens one that is there
  if (key == INVALID_HANDLE_VALUE) return GetLastError();
  LSTATUS status = RegQueryValueExW(key, L"DeviceInterfaceGUIDs", NULL, NULL, NULL, NULL);
  if (status == ERROR_FILE_NOT_FOUND) status = RegQueryValueExW(key, L"DeviceInterfaceGUID", NULL, NULL, NULL, NULL);
  if (status == ERROR_FILE_NOT_FOUND) {
    status = RegSetValueExW(key, L"DeviceInterfaceGUID", 0, REG_SZ, (const BYTE *)LINK_GUID, sizeof LINK_GUID);
  }
  RegCloseKey(key);
  return (DWORD)status;
}

// Windows' own entry in the list of `node`: found by its hardware ID, which is
// the same in every language.
static DWORD find_winusb(HDEVINFO set, SP_DEVINFO_DATA *node, SP_DRVINFO_DATA_W *driver) {
  SP_DEVINSTALL_PARAMS_W params = {.cbSize = sizeof params};
  if (!SetupDiGetDeviceInstallParamsW(set, node, &params)) return GetLastError();
  params.Flags |= DI_ENUMSINGLEINF;
  params.FlagsEx |= DI_FLAGSEX_ALLOWEXCLUDEDDRVS;
  UINT length = GetSystemWindowsDirectoryW(params.DriverPath, MAX_PATH);
  if (length == 0 || wcscat_s(params.DriverPath, MAX_PATH, L"\\INF\\winusb.inf") != 0) return ERROR_PATH_NOT_FOUND;
  if (!SetupDiSetDeviceInstallParamsW(set, node, &params)) return GetLastError();
  if (!SetupDiBuildDriverInfoList(set, node, SPDIT_CLASSDRIVER)) return GetLastError();
  *driver = (SP_DRVINFO_DATA_W){.cbSize = sizeof *driver};
  for (DWORD i = 0; SetupDiEnumDriverInfoW(set, node, SPDIT_CLASSDRIVER, i, driver); i++) {
    union {
      SP_DRVINFO_DETAIL_DATA_W data;
      BYTE bytes[4096];
    } detail = {.data = {.cbSize = sizeof detail.data}};
    if (!SetupDiGetDriverInfoDetailW(set, node, driver, &detail.data, sizeof detail, NULL)) return GetLastError();
    if (_wcsicmp(detail.data.HardwareID, L"USB\\MS_COMP_WINUSB") == 0) return ERROR_SUCCESS;
  }
  return GetLastError() == ERROR_NO_MORE_ITEMS ? NO_WINUSB_INF : GetLastError();
}

static DWORD set_class(HDEVINFO set, SP_DEVINFO_DATA *node, const wchar_t *class_guid) {
  DWORD size = class_guid ? (DWORD)((wcslen(class_guid) + 1) * sizeof *class_guid) : 0;
  return SetupDiSetDeviceRegistryPropertyW(set, node, SPDRP_CLASSGUID, (const BYTE *)class_guid, size) ? ERROR_SUCCESS : GetLastError();
}

static DWORD bind_winusb(HDEVINFO set, SP_DEVINFO_DATA *node) {
  // A device's list holds only drivers of its own class, and one with no driver has none.
  wchar_t before[64] = L"";
  bool had_class = SetupDiGetDeviceRegistryPropertyW(set, node, SPDRP_CLASSGUID, NULL, (BYTE *)before, sizeof before - sizeof *before, NULL);
  DWORD error = set_class(set, node, USB_DEVICE_CLASS);
  if (error) return error;
  SP_DRVINFO_DATA_W driver;
  BOOL restart = FALSE;
  error = find_winusb(set, node, &driver);
  if (!error && !DiInstallDevice(NULL, set, node, &driver, 0, &restart)) error = GetLastError();
  if (error) {
    DWORD undo = set_class(set, node, had_class ? before : NULL);
    if (undo) printf("the device's class could not be put back: error %lu\n", undo);
    return error;
  }
  return restart ? RESTART : ERROR_SUCCESS;
}

// As unplugging it does: the driver starts again and reads the GUID.
static DWORD restart_device(HDEVINFO set, SP_DEVINFO_DATA *node) {
  SP_PROPCHANGE_PARAMS change = {{sizeof change.ClassInstallHeader, DIF_PROPERTYCHANGE}, DICS_PROPCHANGE, DICS_FLAG_GLOBAL, 0};
  if (!SetupDiSetClassInstallParamsW(set, node, &change.ClassInstallHeader, sizeof change)) return GetLastError();
  return SetupDiCallClassInstaller(DIF_PROPERTYCHANGE, set, node) ? ERROR_SUCCESS : GetLastError();
}

static DWORD install(void) {
  jl_winusb_device link = {0};
  DWORD state = look(&link);
  if (state != NO_DRIVER) return state;
  if (!is_admin()) return NOT_ADMIN;
  HDEVINFO set = SetupDiCreateDeviceInfoList(NULL, NULL);
  if (set == INVALID_HANDLE_VALUE) return GetLastError();
  SP_DEVINFO_DATA node = {.cbSize = sizeof node};
  DWORD error = SetupDiOpenDeviceInfoA(set, link.instance, NULL, 0, &node) ? put_guid(set, &node) : GetLastError();
  if (!error) error = _stricmp(link.service, "WinUSB") == 0 ? restart_device(set, &node) : bind_winusb(set, &node);
  SetupDiDestroyDeviceInfoList(set);
  if (error) return error;
  for (int i = 0; (state = look(&link)) != READY && i < 20; i++) Sleep(500);
  return state;
}

int main(int argc, char **argv) {
  // Beside this file lies nothing that an administrator's program may load.
  if (!SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32)) return (int)GetLastError();
  if (argc == 1) {
    jl_winusb_device link = {0};
    return (int)look(&link);
  }
  return argc == 2 && strcmp(argv[1], "--install") == 0 ? (int)install() : ERROR_INVALID_PARAMETER;
}

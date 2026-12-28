// The one question the fake cannot answer: does this Windows let a program put
// its own winusb.inf on a device whose IDs that file does not name? Makes a
// device that is not there (ROOT\JETLINKTEST), installs, looks, and removes it.
// Needs an administrator. Only for a machine of GitHub.
#define main tool_main
#include "main.c"
#undef main

int main(void) {
  char github[8];
  if (GetEnvironmentVariableA("GITHUB_ACTIONS", github, sizeof github) == 0) {
    printf("This makes a device in Windows. It runs only on GitHub.\n");
    return 2;
  }
  static const wchar_t ids[] = L"ROOT\\JETLINKTEST\0";
  const GUID none = {0};
  SP_DEVINFO_DATA node = {.cbSize = sizeof node};
  HDEVINFO set = SetupDiCreateDeviceInfoList(NULL, NULL);
  if (set == INVALID_HANDLE_VALUE || !SetupDiCreateDeviceInfoW(set, L"JETLINKTEST", &none, NULL, NULL, DICD_GENERATE_ID, &node) ||
      !SetupDiSetDeviceRegistryPropertyW(set, &node, SPDRP_HARDWAREID, (const BYTE *)ids, sizeof ids) ||
      !SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, &node)) {
    printf("the test device could not be made: error 0x%lx\n", GetLastError());
    return 1;
  }
  DWORD guid = put_guid(set, &node), result = bind_winusb(set, &node);
  char service[64] = "", key_name[64] = "";
  SetupDiGetDeviceRegistryPropertyA(set, &node, SPDRP_SERVICE, NULL, (BYTE *)service, sizeof service - 1, NULL);
  HKEY key = SetupDiOpenDevRegKey(set, &node, DICS_FLAG_GLOBAL, 0, DIREG_DEV, KEY_READ);
  DWORD size = sizeof key_name;
  if (key != INVALID_HANDLE_VALUE) {
    RegGetValueA(key, NULL, "DeviceInterfaceGUID", RRF_RT_REG_SZ, NULL, key_name, &size);
    RegCloseKey(key);
  }
  printf("GUID: 0x%lx, installation: 0x%lx, driver: \"%s\", GUID after it: \"%s\"\n", guid, result, service, key_name);
  if (!SetupDiCallClassInstaller(DIF_REMOVE, set, &node)) printf("the test device could not be removed: error 0x%lx\n", GetLastError());
  SetupDiDestroyDeviceInfoList(set);
  return guid == 0 && (result == 0 || result == RESTART) && _stricmp(service, "WinUSB") == 0 && key_name[0] == '{' ? 0 : 1;
}

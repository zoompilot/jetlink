// The tool against a fake Windows: the calls below replace the real ones, so no
// device and no registry is touched. Exits 1 when a test fails.
#define UNICODE
#include <windows.h>

#include <cfgmgr32.h>
#include <newdev.h>
#include <setupapi.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

#include "jl_winusb.h"

static int checks, failures;
static void check(bool ok, int line, const char *what) {
  checks++;
  if (!ok) {
    failures++;
    printf("tests.c:%d: %s\n", line, what);
  }
}
#define CHECK(x) check(x, __LINE__, #x)

// --- the fake ------------------------------------------------------------

#define COMMA "USB\\VID_1209&PID_0001\\abc"

static struct {
  jl_winusb_device devices[2];
  int count;                 // -1: Windows cannot list them
  const wchar_t *name;       // what each device calls itself; NULL: it cannot be read
  bool admin, no_entry, keeps_failing;
  DWORD install_error;       // what DiInstallDevice fails with
  int unplug_after;          // the comma is gone after so many looks; 0: it stays
  // what the tool did
  int looks, installs, restarts, guids_written;
  bool has_guid, had_class;
  char opened[201];
  wchar_t class_guid[64], inf[MAX_PATH];
  DWORD flags, flags_ex;
  int listed;                // the entry of winusb.inf that was installed
} fake;

static bool fails(DWORD error) {
  SetLastError(error);
  return error == ERROR_SUCCESS;
}
static void bound(void) {
  strcpy_s(fake.devices[0].service, sizeof fake.devices[0].service, "WINUSB");
  fake.devices[0].problem = 0;
  fake.devices[0].path_error = fake.has_guid ? 0 : ERROR_FILE_NOT_FOUND;
  strcpy_s(fake.devices[0].path, sizeof fake.devices[0].path, fake.has_guid && !fake.keeps_failing ? "\\\\?\\usb#comma" : "");
}

static int fake_find(jl_winusb_device *out, int capacity, jl_winusb_error *err) {
  if (++fake.looks == fake.unplug_after) fake.count = 0;
  if (fake.count < 0) {
    err->code = ERROR_ACCESS_DENIED;
    strcpy_s(err->text, sizeof err->text, "listing failed");
  }
  for (int i = 0; i < fake.count && i < capacity; i++) out[i] = fake.devices[i];
  return fake.count;
}
static CONFIGRET fake_Locate(DEVINST *node, char *instance, ULONG flags) {
  (void)instance, (void)flags;
  *node = 1;
  return fake.name ? CR_SUCCESS : CR_NO_SUCH_DEVNODE;
}
static CONFIGRET fake_Property(DEVINST node, const DEVPROPKEY *key, DEVPROPTYPE *type, BYTE *buffer, ULONG *size, ULONG flags) {
  (void)node, (void)flags;
  CHECK(key->pid == 4 && key->fmtid.Data1 == 0x540b947e);
  *type = DEVPROP_TYPE_STRING;
  wcscpy_s((wchar_t *)buffer, *size / sizeof(wchar_t), fake.name);
  return CR_SUCCESS;
}
static BOOL fake_Membership(HANDLE token, PSID sid, BOOL *member) {
  (void)token, (void)sid;
  *member = fake.admin;
  return TRUE;
}
static HDEVINFO fake_CreateList(const GUID *class_guid, HWND window) {
  (void)class_guid, (void)window;
  return &fake;
}
static BOOL fake_DestroyList(HDEVINFO set) {
  return set == &fake;
}
static BOOL fake_Open(HDEVINFO set, const char *instance, HWND window, DWORD flags, SP_DEVINFO_DATA *node) {
  (void)set, (void)window, (void)flags, (void)node;
  strcpy_s(fake.opened, sizeof fake.opened, instance);
  return TRUE;
}
static HKEY fake_DevKey(HDEVINFO set, SP_DEVINFO_DATA *node, DWORD scope, DWORD profile, DWORD kind, HINF inf, const wchar_t *section) {
  (void)set, (void)node, (void)scope, (void)profile, (void)inf, (void)section;
  CHECK(kind == DIREG_DEV);
  return (HKEY)&fake;
}
static LSTATUS fake_Query(HKEY key, const wchar_t *name, DWORD *reserved, DWORD *type, BYTE *data, DWORD *size) {
  (void)key, (void)reserved, (void)type, (void)data, (void)size;
  return fake.has_guid && wcscmp(name, L"DeviceInterfaceGUIDs") == 0 ? ERROR_SUCCESS : ERROR_FILE_NOT_FOUND;
}
static LSTATUS fake_SetValue(HKEY key, const wchar_t *name, DWORD reserved, DWORD type, const BYTE *data, DWORD size) {
  (void)key, (void)reserved;
  CHECK(wcscmp(name, L"DeviceInterfaceGUID") == 0 && type == REG_SZ && size == 78 && ((const wchar_t *)data)[38] == 0);
  CHECK(fake.installs == 0 && fake.restarts == 0);  // before the driver starts
  fake.guids_written++;
  fake.has_guid = true;
  return ERROR_SUCCESS;
}
static LSTATUS fake_CloseKey(HKEY key) {
  return key == (HKEY)&fake ? ERROR_SUCCESS : ERROR_INVALID_HANDLE;
}
static BOOL fake_GetProperty(HDEVINFO set, SP_DEVINFO_DATA *node, DWORD property, DWORD *type, BYTE *buffer, DWORD size, DWORD *needed) {
  (void)set, (void)node, (void)type, (void)needed;
  CHECK(property == SPDRP_CLASSGUID);
  if (!fake.had_class) return fails(ERROR_INVALID_DATA);
  wcscpy_s((wchar_t *)buffer, size / sizeof(wchar_t), fake.class_guid);
  return TRUE;
}
static BOOL fake_SetProperty(HDEVINFO set, SP_DEVINFO_DATA *node, DWORD property, const BYTE *data, DWORD size) {
  (void)set, (void)node;
  CHECK(property == SPDRP_CLASSGUID && (data != NULL) == (size > 0));
  wcscpy_s(fake.class_guid, 64, data ? (const wchar_t *)data : L"");
  return TRUE;
}
static BOOL fake_GetParams(HDEVINFO set, SP_DEVINFO_DATA *node, SP_DEVINSTALL_PARAMS_W *params) {
  (void)set, (void)node, (void)params;
  return TRUE;
}
static BOOL fake_SetParams(HDEVINFO set, SP_DEVINFO_DATA *node, SP_DEVINSTALL_PARAMS_W *params) {
  (void)set, (void)node;
  fake.flags = params->Flags;
  fake.flags_ex = params->FlagsEx;
  wcscpy_s(fake.inf, MAX_PATH, params->DriverPath);
  return TRUE;
}
static BOOL fake_Build(HDEVINFO set, SP_DEVINFO_DATA *node, DWORD type) {
  (void)set, (void)node;
  CHECK(wcscmp(fake.class_guid, L"{88BAE032-5A81-49F0-BC3D-A4FF138216D6}") == 0);  // else Windows' list is empty
  return type == SPDIT_CLASSDRIVER;
}
static BOOL fake_Enum(HDEVINFO set, SP_DEVINFO_DATA *node, DWORD type, DWORD i, SP_DRVINFO_DATA_W *driver) {
  (void)set, (void)node, (void)type;
  if (i >= (fake.no_entry ? 1u : 2u)) return fails(ERROR_NO_MORE_ITEMS);
  driver->Reserved = i;
  return TRUE;
}
static BOOL fake_Detail(HDEVINFO set, SP_DEVINFO_DATA *node, SP_DRVINFO_DATA_W *driver, SP_DRVINFO_DETAIL_DATA_W *detail, DWORD size, DWORD *needed) {
  (void)set, (void)node, (void)needed;
  wcscpy_s(detail->HardwareID, (size - offsetof(SP_DRVINFO_DETAIL_DATA_W, HardwareID)) / sizeof(wchar_t),
           driver->Reserved == 1 ? L"USB\\MS_COMP_WINUSB" : L"USB\\SOMETHING_ELSE");
  return TRUE;
}
static BOOL WINAPI fake_Install(HWND window, HDEVINFO set, SP_DEVINFO_DATA *node, SP_DRVINFO_DATA_W *driver, DWORD flags, BOOL *restart) {
  (void)window, (void)set, (void)node, (void)restart;
  CHECK(flags == 0);
  fake.installs++;
  fake.listed = (int)driver->Reserved;
  if (fake.install_error) return fails(fake.install_error);
  bound();
  return TRUE;
}
static BOOL fake_SetClassParams(HDEVINFO set, SP_DEVINFO_DATA *node, SP_CLASSINSTALL_HEADER *header, DWORD size) {
  (void)set, (void)node;
  CHECK(header->InstallFunction == DIF_PROPERTYCHANGE && size == sizeof(SP_PROPCHANGE_PARAMS));
  return ((SP_PROPCHANGE_PARAMS *)header)->StateChange == DICS_PROPCHANGE;
}
static BOOL fake_CallInstaller(DI_FUNCTION function, HDEVINFO set, SP_DEVINFO_DATA *node) {
  (void)set, (void)node;
  CHECK(function == DIF_PROPERTYCHANGE);
  fake.restarts++;
  bound();
  return TRUE;
}
static void fake_Sleep(DWORD ms) {
  (void)ms;
}

#define jl_winusb_find fake_find
#define CM_Locate_DevNodeA fake_Locate
#define CM_Get_DevNode_PropertyW fake_Property
#define CheckTokenMembership fake_Membership
#define SetupDiCreateDeviceInfoList fake_CreateList
#define SetupDiDestroyDeviceInfoList fake_DestroyList
#define SetupDiOpenDeviceInfoA fake_Open
#define SetupDiCreateDevRegKeyW fake_DevKey
#define RegQueryValueExW fake_Query
#define RegSetValueExW fake_SetValue
#define RegCloseKey fake_CloseKey
#define SetupDiGetDeviceRegistryPropertyW fake_GetProperty
#define SetupDiSetDeviceRegistryPropertyW fake_SetProperty
#define SetupDiGetDeviceInstallParamsW fake_GetParams
#define SetupDiSetDeviceInstallParamsW fake_SetParams
#define SetupDiBuildDriverInfoList fake_Build
#define SetupDiEnumDriverInfoW fake_Enum
#define SetupDiGetDriverInfoDetailW fake_Detail
#define DiInstallDevice fake_Install
#define SetupDiSetClassInstallParamsW fake_SetClassParams
#define SetupDiCallClassInstaller fake_CallInstaller
#define Sleep fake_Sleep
#define main tool_main
#include "main.c"
#undef main

// A comma with no driver, and an administrator.
static void reset(void) {
  memset(&fake, 0, sizeof fake);
  fake.count = 1;
  fake.name = L"jetlink";
  fake.admin = true;
  fake.devices[0].link = 1;
  fake.devices[0].problem = 28;
  strcpy_s(fake.devices[0].instance, sizeof fake.devices[0].instance, COMMA);
}
static DWORD tool(char *argument) {
  char *argv[] = {"jetlink-usb-driver.exe", argument, NULL};
  return (DWORD)tool_main(argument ? 2 : 1, argv);
}
static bool untouched(void) {
  return fake.installs + fake.restarts + fake.guids_written == 0 && fake.opened[0] == 0 && fake.class_guid[0] == 0;
}
static char INSTALL[] = "--install";

static void test_look(void) {
  reset();
  CHECK(tool(NULL) == NO_DRIVER && untouched());
  fake.count = 0;
  CHECK(tool(NULL) == NO_COMMA);
  fake.count = -1;
  CHECK(tool(NULL) == ERROR_ACCESS_DENIED);  // an error is not "no comma"

  reset();  // Zadig's, with its own GUID
  fake.has_guid = true;
  bound();
  CHECK(tool(NULL) == READY && tool(INSTALL) == READY && untouched());

  reset();  // set by hand in Device Manager
  bound();
  CHECK(tool(NULL) == NO_DRIVER && untouched());

  reset();  // bound, but Windows cannot start it
  fake.has_guid = fake.keeps_failing = true;
  bound();
  fake.devices[0].problem = 10;
  fake.devices[0].path_error = ERROR_NOT_FOUND;
  CHECK(tool(NULL) == CANNOT_OPEN && tool(INSTALL) == CANNOT_OPEN && untouched());
}

static void test_other_devices(void) {
  reset();
  fake.name = L"Somebody's keyboard";  // the same test number
  CHECK(tool(NULL) == NO_COMMA && tool(INSTALL) == NO_COMMA && untouched());
  fake.name = NULL;
  CHECK(tool(INSTALL) == NO_COMMA && untouched());
  reset();
  fake.devices[0].link = 0;  // the device around the interface
  CHECK(tool(INSTALL) == NO_COMMA && untouched());
  fake.devices[1] = fake.devices[0];
  fake.devices[1].link = 1;
  strcpy_s(fake.devices[1].instance, sizeof fake.devices[1].instance, COMMA "&MI_00");
  fake.count = 2;
  fake.install_error = ERROR_CANCELLED;
  CHECK(tool(INSTALL) == ERROR_CANCELLED && strcmp(fake.opened, COMMA "&MI_00") == 0);
}

static void test_install(void) {
  reset();
  CHECK(tool(INSTALL) == READY && strcmp(fake.opened, COMMA) == 0);
  CHECK(fake.installs == 1 && fake.restarts == 0 && fake.guids_written == 1 && fake.listed == 1);
  CHECK((fake.flags & DI_ENUMSINGLEINF) && (fake.flags_ex & DI_FLAGSEX_ALLOWEXCLUDEDDRVS));
  wchar_t inf[MAX_PATH];
  GetSystemWindowsDirectoryW(inf, MAX_PATH);
  wcscat_s(inf, MAX_PATH, L"\\INF\\winusb.inf");
  CHECK(wcscmp(fake.inf, inf) == 0);
  CHECK(tool(INSTALL) == READY && fake.installs == 1);  // a second time changes nothing

  reset();  // another driver
  strcpy_s(fake.devices[0].service, sizeof fake.devices[0].service, "libusbK");
  CHECK(tool(INSTALL) == READY && fake.installs == 1);

  reset();  // WinUSB without a GUID: only the GUID and a restart of the device
  bound();
  CHECK(tool(INSTALL) == READY && fake.installs == 0 && fake.restarts == 1 && fake.guids_written == 1);
}

static void test_install_fails(void) {
  reset();
  fake.admin = false;
  CHECK(tool(INSTALL) == NOT_ADMIN && untouched());

  reset();
  fake.install_error = ERROR_ACCESS_DISABLED_BY_POLICY;
  CHECK(tool(INSTALL) == ERROR_ACCESS_DISABLED_BY_POLICY && fake.class_guid[0] == 0);
  reset();
  fake.had_class = true;
  wcscpy_s(fake.class_guid, 64, L"{before}");
  fake.no_entry = true;
  CHECK(tool(INSTALL) == NO_WINUSB_INF && fake.installs == 0 && wcscmp(fake.class_guid, L"{before}") == 0);

  reset();  // unplugged while the person answered the prompt, and right after the driver
  fake.unplug_after = 1;
  CHECK(tool(INSTALL) == NO_COMMA && untouched());
  reset();
  fake.unplug_after = 2;
  CHECK(tool(INSTALL) == NO_COMMA && fake.installs == 1);

  reset();  // installed, but it does not open
  fake.keeps_failing = true;
  CHECK(tool(INSTALL) == CANNOT_OPEN && fake.installs == 1);
  char other[] = "--anything";
  reset();
  CHECK(tool(other) == ERROR_INVALID_PARAMETER && untouched());
}

int main(void) {
  test_look();
  test_other_devices();
  test_install();
  test_install_fails();
  printf("%d checks, %d failed\n", checks, failures);
  return failures ? 1 : 0;
}

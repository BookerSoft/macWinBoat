// Lets Windows apps work at the top level of the shared home folder.
//
// Windows is given a folder of links to the visible items in the home folder
// (see SharedFolder.swift), so that keys and app data stay out of reach. A file
// created next to those links would not end up in the home folder. So FreeRDP's
// file calls are redirected here: LINKS/name becomes HOME/name.
//
// The one rule that keeps private items private: a name that exists in the home
// folder but has no link is refused. The folder of links stays read-only, so a
// call that isn't redirected can't change anything either.

#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <winpr/error.h>
#include <winpr/file.h>
#include <winpr/path.h>
#include <winpr/string.h>

static const char* links;
static const char* home;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

__attribute__((constructor)) static void load(void)
{
	links = getenv("MWB_LINKS");
	home = getenv("MWB_HOME");
	if (!links || !*links || !home || !*home)
		links = home = NULL;
}

typedef struct
{
	WCHAR* path;         // what to pass on; NULL if refused
	char name[NAME_MAX + 1]; // the home item involved, or empty
} Target;

static bool exists(const char* folder, const char* name, struct stat* info)
{
	char path[PATH_MAX];
	struct stat ignored;
	const int length = snprintf(path, sizeof(path), "%s/%s", folder, name);
	if (length < 0 || (size_t)length >= sizeof(path))
		return true; // can't tell, so callers refuse it
	return lstat(path, info ? info : &ignored) == 0 || errno != ENOENT;
}

static Target refuse(Target target)
{
	free(target.path);
	target.path = NULL;
	target.name[0] = '\0';
	SetLastError(ERROR_ACCESS_DENIED);
	return target;
}

static Target redirect(const WCHAR* original)
{
	Target target = { 0 };
	char* path = original ? ConvertWCharToUtf8Alloc(original, NULL) : NULL;
	if (!path)
		return refuse(target);
	const size_t prefix = links ? strlen(links) : 0;
	const char* rest = path + prefix;
	if (links && strncmp(path, links, prefix) == 0 && (*rest == '/' || *rest == '\0'))
		rest += strspn(rest, "/");
	else
		rest = "";
	// Outside the folder of links, or a listing of that folder itself.
	if (*rest == '\0' || strcmp(rest, "*") == 0)
	{
		free(path);
		target.path = _wcsdup(original);
		return target.path ? target : refuse(target);
	}

	const size_t length = strcspn(rest, "/");
	char full[PATH_MAX];
	const int size = snprintf(full, sizeof(full), "%s/%s", home, rest);
	if (length >= sizeof(target.name) || size < 0 || (size_t)size >= sizeof(full) || *rest == '.')
	{
		free(path);
		return refuse(target);
	}
	memcpy(target.name, rest, length);
	target.name[length] = '\0';
	free(path);
	if (exists(home, target.name, NULL) && !exists(links, target.name, NULL))
		return refuse(target);
	target.path = ConvertUtf8ToWCharAlloc(full, NULL);
	return target.path ? target : refuse(target);
}

/// Makes the link for a home item match whether the item exists.
static void updateLink(const Target* target)
{
	if (target->name[0] == '\0')
		return;
	const DWORD error = GetLastError();
	struct stat info;
	const bool wanted = exists(home, target->name, &info) && !S_ISLNK(info.st_mode);
	pthread_mutex_lock(&lock);
	if (wanted != exists(links, target->name, NULL))
	{
		char link[PATH_MAX];
		char item[PATH_MAX];
		snprintf(link, sizeof(link), "%s/%s", links, target->name);
		snprintf(item, sizeof(item), "%s/%s", home, target->name);
		chmod(links, 0700);
		if (wanted)
			(void)symlink(item, link);
		else
			(void)unlink(link);
		chmod(links, 0500);
	}
	pthread_mutex_unlock(&lock);
	SetLastError(error);
}

static void done(Target* target)
{
	const DWORD error = GetLastError();
	free(target->path);
	SetLastError(error);
}

// MARK: - Replaced functions

#define REPLACE(original, replacement)                                 \
	__attribute__((used, section("__DATA,__interpose"))) static struct \
	{                                                                  \
		const void* with;                                              \
		const void* what;                                              \
	} interpose_##original = { (const void*)replacement, (const void*)original };

#define FORWARD(type, refused, function, changes, parameters, ...) \
	static type shared_##function parameters                       \
	{                                                              \
		Target target = redirect(path);                            \
		if (!target.path)                                          \
			return refused;                                        \
		const type result = function(__VA_ARGS__);                 \
		if (changes)                                               \
			updateLink(&target);                                   \
		done(&target);                                             \
		return result;                                             \
	}                                                              \
	REPLACE(function, shared_##function)

BOOL winpr_RemoveDirectory_RecursiveW(LPCWSTR path);

FORWARD(HANDLE, INVALID_HANDLE_VALUE, CreateFileW, true,
        (LPCWSTR path, DWORD access, DWORD share, LPSECURITY_ATTRIBUTES security, DWORD creation, DWORD flags, HANDLE model),
        target.path, access, share, security, creation, flags, model)
FORWARD(BOOL, FALSE, CreateDirectoryW, true, (LPCWSTR path, LPSECURITY_ATTRIBUTES security), target.path, security)
FORWARD(BOOL, FALSE, DeleteFileW, true, (LPCWSTR path), target.path)
FORWARD(BOOL, FALSE, winpr_RemoveDirectory_RecursiveW, true, (LPCWSTR path), target.path)
FORWARD(BOOL, FALSE, SetFileAttributesW, false, (LPCWSTR path, DWORD attributes), target.path, attributes)
FORWARD(DWORD, INVALID_FILE_ATTRIBUTES, GetFileAttributesW, false, (LPCWSTR path), target.path)
FORWARD(BOOL, FALSE, GetFileAttributesExW, false, (LPCWSTR path, GET_FILEEX_INFO_LEVELS level, LPVOID info),
        target.path, level, info)
FORWARD(BOOL, FALSE, PathFileExistsW, false, (LPCWSTR path), target.path)
FORWARD(BOOL, FALSE, PathIsDirectoryEmptyW, false, (LPCWSTR path), target.path)
FORWARD(HANDLE, INVALID_HANDLE_VALUE, FindFirstFileW, false, (LPCWSTR path, LPWIN32_FIND_DATAW data), target.path, data)

static BOOL shared_MoveFileExW(LPCWSTR from, LPCWSTR to, DWORD flags)
{
	Target source = redirect(from);
	if (!source.path)
		return FALSE;
	Target target = redirect(to);
	if (!target.path)
	{
		done(&source);
		return FALSE;
	}
	const BOOL result = MoveFileExW(source.path, target.path, flags);
	updateLink(&source);
	updateLink(&target);
	done(&source);
	done(&target);
	return result;
}
REPLACE(MoveFileExW, shared_MoveFileExW)

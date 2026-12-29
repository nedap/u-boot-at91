#!/bin/sh
# SPDX-License-Identifier: GPL-2.0+
#
# Compiles the two functions of fs/fs.c behind a load for the host, with a file
# system and a memory map that only record what they are asked for: the length
# that is checked is the length that is read, and the file system is closed after.
#
# Usage: test-load-length.sh [fs.c]
# Needs a C compiler.
set -eu

fs=${1:-$(cd "$(dirname "$0")/../../.." && pwd)/fs/fs.c}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

source_of() { sed -n "/^static int $1(/,/^}/p" "$fs"; }
{
	cat <<'END'
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/types.h>

#define CONFIG_IS_ENABLED(option) 1
#define LMB_NONE 0
#define lmb_dump_all() do { } while (0)
#define log_err(...) do { } while (0)
#define log_debug(...) do { } while (0)
#define map_sysmem(addr, len) ((void *)(addr))
#define unmap_sysmem(buf) do { } while (0)
#define fs_close() (closed++)

/* 32-bit, as on the board */
typedef uint32_t phys_addr_t, phys_size_t;

struct fstype_info {
	int (*size)(const char *filename, loff_t *size);
	int (*read)(const char *filename, void *buf, loff_t offset, loff_t len, loff_t *actread);
};

#define RAM 0x70000000UL
#define RAM_SIZE 0x1000

static loff_t file_size, checked, asked;
static int answer, size_answer;	/* of the file system */
static int closed;

static int lmb_alloc_addr(phys_addr_t base, phys_size_t size, uint32_t flags)
{
	checked = size;
	return base >= RAM && base - RAM < RAM_SIZE && size <= RAM + RAM_SIZE - base ? 0 : -1;
}

static int size(const char *filename, loff_t *size)
{
	*size = file_size;
	return size_answer;
}

static int read(const char *filename, void *buf, loff_t offset, loff_t len, loff_t *actread)
{
	loff_t left = offset < file_size ? file_size - offset : 0;

	asked = len;
	*actread = len && len < left ? len : left;
	return answer;
}

static struct fstype_info recorder = { size, read };
#define fs_get_info(type) (&recorder)
END
	source_of fs_read_lmb_check
	source_of _fs_read
	cat <<'END'

static int count, fails;

/* length: what the read is asked for, or -1 when there is no read */
static void check(const char *name, loff_t size, loff_t offset, loff_t len, int want, loff_t length,
		  loff_t got)
{
	loff_t actread = -1;
	int ret;

	file_size = size;
	checked = -1;
	asked = -1;
	closed = 0;
	ret = _fs_read("file", RAM, offset, len, 1, &actread);
	count++;
	if (ret == want && asked == length && actread == got &&
	    (asked == -1 || (asked == checked && closed == 1)))
		return;
	fails++;
	printf("FAILED: %s: returns %d, checked %lld, asked %lld, got %lld, closed %d times\n",
	       name, ret, (long long)checked, (long long)asked, (long long)actread, closed);
}

int main(void)
{
	check("whole file", 100, 0, 0, 0, 100, 100);
	check("part of the file", 100, 0, 40, 0, 40, 40);
	check("rest of the file", 100, 60, 0, 0, 40, 40);
	check("more than the file", 100, 0, 200, 0, 100, 100);
	check("more than the rest", 100, 60, 200, 0, 40, 40);
	check("file as large as the RAM", RAM_SIZE, 0, 0, 0, RAM_SIZE, RAM_SIZE);
	check("file one byte larger", RAM_SIZE + 1, 0, 0, -ENOSPC, -1, -1);
	check("file of 4 GiB and 100 bytes", 0x100000064, 0, 0, -ENOSPC, -1, -1);

	/* nothing to read: the file system still answers, and is never asked for 0 bytes */
	check("empty file", 0, 0, 0, 0, 1, 0);
	check("at the end", 100, 100, 0, 0, 1, 0);
	check("past the end", 100, 101, 40, 0, 1, 0);
	answer = -1;
	check("nothing to read, an error", 0, 0, 0, -1, 1, 0);
	answer = 0;
	size_answer = -ENOENT;
	check("no size, an error", 100, 0, 0, -ENOENT, -1, -1);

	printf("%d cases, %d failures\n", count, fails);
	return !!fails;
}
END
} > "$work/test.c"
${CC:-cc} -o "$work/test" "$work/test.c"
"$work/test"

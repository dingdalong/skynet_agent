#include "internal.h"
#include <stdint.h>

enum { DIFF_BYTES = 48 * 1024, DIFF_ROWS = 2000, DIFF_CELLS = 1024 * 1024 };

typedef struct {
    const char *text;
    size_t length;
    int newline;
} DiffLine;

typedef struct {
    DiffLine *items;
    size_t count;
} DiffLines;

typedef struct {
    ar_patch_range *items;
    size_t count, capacity;
} DiffRanges;

static int read_lines(DiffLines *lines, const char *text) {
    size_t count = 0;
    for (const char *p = text; *p; ++p)
        if (*p == '\n' || !p[1])
            count++;
    if (!count)
        return 0;
    lines->items = malloc(count * sizeof(*lines->items));
    if (!lines->items)
        return -1;
    while (*text) {
        const char *end = strchr(text, '\n');
        size_t length = end ? (size_t)(end - text) : strlen(text);
        size_t body = length - (end && length && text[length - 1] == '\r');
        lines->items[lines->count++] = (DiffLine){text, body, end != NULL};
        text += length + (end != NULL);
    }
    return 0;
}

static int equal_line(DiffLine a, DiffLine b) {
    return a.length == b.length && a.newline == b.newline && !memcmp(a.text, b.text, a.length);
}

static int add_range(DiffRanges *ranges, ar_patch_range range) {
    if (!range.old_count && !range.new_count)
        return 0;
    if (ranges->count >= DIFF_ROWS)
        return -1;
    if (ranges->count == ranges->capacity) {
        size_t capacity = ranges->capacity ? 2 * ranges->capacity : 8;
        ar_patch_range *next = realloc(ranges->items, capacity * sizeof(*next));
        if (!next)
            return -1;
        ranges->items = next;
        ranges->capacity = capacity;
    }
    ranges->items[ranges->count++] = range;
    return 0;
}

// The executor already identified which ranges may change. Compare actual source
// and replacement lines only there, so distant hunks don't make the LCS quadratic.
static int compare_range(DiffRanges *changes, const DiffLines *old, const DiffLines *new,
                         ar_patch_range range, size_t *cells_left) {
    while (range.old_count && range.new_count &&
           equal_line(old->items[range.old_start], new->items[range.new_start])) {
        range.old_start++;
        range.new_start++;
        range.old_count--;
        range.new_count--;
    }
    while (range.old_count && range.new_count &&
           equal_line(old->items[range.old_start + range.old_count - 1],
                      new->items[range.new_start + range.new_count - 1])) {
        range.old_count--;
        range.new_count--;
    }
    if (!range.old_count || !range.new_count)
        return add_range(changes, range);

    size_t width = range.new_count + 1, height = range.old_count + 1;
    if (height > *cells_left / width)
        return -1;
    *cells_left -= height * width;
    uint32_t *lcs = calloc(height * width, sizeof(*lcs));
    if (!lcs)
        return -1;
    const DiffLine *a = old->items + range.old_start, *b = new->items + range.new_start;
    for (size_t i = range.old_count; i--;) {
        for (size_t j = range.new_count; j--;) {
            uint32_t drop = lcs[(i + 1) * width + j], insert = lcs[i * width + j + 1];
            lcs[i * width + j] = equal_line(a[i], b[j]) ? 1 + lcs[(i + 1) * width + j + 1]
                                                    : drop > insert ? drop : insert;
        }
    }
    int result = 0;
    size_t i = 0, j = 0, old_start = 0, new_start = 0;
    while (i < range.old_count && j < range.new_count) {
        if (equal_line(a[i], b[j])) {
            result = add_range(changes, (ar_patch_range){range.old_start + old_start, i - old_start,
                                                        range.new_start + new_start, j - new_start});
            if (result)
                break;
            old_start = ++i;
            new_start = ++j;
        } else if (lcs[(i + 1) * width + j] >= lcs[i * width + j + 1]) {
            i++;
        } else {
            j++;
        }
    }
    if (!result)
        result = add_range(changes, (ar_patch_range){range.old_start + old_start, range.old_count - old_start,
                                                    range.new_start + new_start, range.new_count - new_start});
    free(lcs);
    return result;
}

static int valid_utf8(const char *text, size_t length) {
    const unsigned char *p = (const unsigned char *)text, *end = p + length;
    while (p < end) {
        unsigned char c = *p++;
        if (c < 0x80)
            continue;
        if (c < 0xc2 || c > 0xf4)
            return 0;
        size_t extra = c < 0xe0 ? 1 : c < 0xf0 ? 2 : 3;
        if ((size_t)(end - p) < extra || (c == 0xe0 && *p < 0xa0) || (c == 0xed && *p >= 0xa0) ||
            (c == 0xf0 && *p < 0x90) || (c == 0xf4 && *p >= 0x90))
            return 0;
        while (extra--)
            if ((*p++ & 0xc0) != 0x80)
                return 0;
    }
    return 1;
}

static void diff_line(ar_buffer *out, char sign, DiffLine line, size_t *rows) {
    if (++*rows > DIFF_ROWS || out->length + line.length + 32 > DIFF_BYTES || !valid_utf8(line.text, line.length)) {
        out->failed = 1;
        return;
    }
    append(out, &sign, 1);
    append(out, line.text, line.length);
    puts_buffer(out, line.newline ? "\n" : "\n\\ No newline at end of file\n");
}

static void render_changes(ar_buffer *out, const DiffRanges *changes, const DiffLines *old, const DiffLines *new) {
    size_t rows = 0;
    for (size_t i = 0; i < changes->count && !out->failed;) {
        ar_patch_range first = changes->items[i];
        size_t end = i, old_end = first.old_start + first.old_count, new_end = first.new_start + first.new_count;
        // One line of context on each side, merged if the context touches.
        while (end + 1 < changes->count && changes->items[end + 1].old_start - old_end <= 2) {
            ar_patch_range next = changes->items[++end];
            old_end = next.old_start + next.old_count;
            new_end = next.new_start + next.new_count;
        }
        size_t leading = first.old_start && first.new_start;
        size_t trailing = old_end < old->count && new_end < new->count;
        size_t old_index = first.old_start - leading, new_index = first.new_start - leading;
        size_t old_count = old_end + trailing - old_index, new_count = new_end + trailing - new_index;
        char header[128];
        snprintf(header, sizeof(header), "@@ -%zu,%zu +%zu,%zu @@\n", old_index + (old_count > 0), old_count,
                 new_index + (new_count > 0), new_count);
        puts_buffer(out, header);
        for (; i <= end && !out->failed; ++i) {
            ar_patch_range change = changes->items[i];
            while (old_index < change.old_start && !out->failed) {
                diff_line(out, ' ', old->items[old_index++], &rows);
                new_index++;
            }
            for (size_t j = 0; j < change.old_count && !out->failed; ++j)
                diff_line(out, '-', old->items[old_index++], &rows);
            for (size_t j = 0; j < change.new_count && !out->failed; ++j)
                diff_line(out, '+', new->items[new_index++], &rows);
        }
        if (trailing && !out->failed)
            diff_line(out, ' ', old->items[old_index], &rows);
    }
}

char *ar_patch_diff(const char *before, const char *after, const ar_patch_range *ranges, size_t count) {
    DiffLines old = {0}, new = {0};
    DiffRanges changes = {0};
    ar_buffer result = {0};
    size_t cells_left = DIFF_CELLS;
    if (read_lines(&old, before) || read_lines(&new, after)) {
        result.failed = 1;
    } else if (!old.count || !new.count) {
        result.failed = add_range(&changes, (ar_patch_range){0, old.count, 0, new.count}) != 0;
    } else {
        size_t old_used = 0, new_used = 0;
        for (size_t i = 0; i < count && !result.failed; ++i) {
            ar_patch_range range = ranges[i];
            // A blank, unterminated final line is not present on disk.
            if (range.new_start > new.count)
                range.new_start = new.count;
            if (range.new_count > new.count - range.new_start)
                range.new_count = new.count - range.new_start;
            if (range.old_start - old_used > range.new_start - new_used) {
                size_t missing = (range.old_start - old_used) - (range.new_start - new_used);
                range.old_start -= missing;
                range.old_count += missing;
            }
            // Appending or deleting at EOF can also change the preceding line's ending.
            if (range.old_start > old_used && range.new_start > new_used &&
                !equal_line(old.items[range.old_start - 1], new.items[range.new_start - 1])) {
                range.old_start--;
                range.new_start--;
                range.old_count++;
                range.new_count++;
            }
            result.failed = compare_range(&changes, &old, &new, range, &cells_left) != 0;
            old_used = range.old_start + range.old_count;
            new_used = range.new_start + range.new_count;
        }
    }
    if (!result.failed)
        render_changes(&result, &changes, &old, &new);
    free(old.items);
    free(new.items);
    free(changes.items);
    return finish(&result);
}

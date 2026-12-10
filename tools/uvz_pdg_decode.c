// CCITT T.4 run codes, ordered by terminating length and then by makeup length.
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static const char *const white_codes[] = {
    "00110101", "000111", "0111", "1000", "1011", "1100", "1110", "1111",
    "10011", "10100", "00111", "01000", "001000", "000011", "110100", "110101",
    "101010", "101011", "0100111", "0001100", "0001000", "0010111", "0000011", "0000100",
    "0101000", "0101011", "0010011", "0100100", "0011000", "00000010", "00000011", "00011010",
    "00011011", "00010010", "00010011", "00010100", "00010101", "00010110", "00010111", "00101000",
    "00101001", "00101010", "00101011", "00101100", "00101101", "00000100", "00000101", "00001010",
    "00001011", "01010010", "01010011", "01010100", "01010101", "00100100", "00100101", "01011000",
    "01011001", "01011010", "01011011", "01001010", "01001011", "00110010", "00110011", "00110100",
    "11011", "10010", "010111", "0110111", "00110110", "00110111", "01100100", "01100101",
    "01101000", "01100111", "011001100", "011001101", "011010010", "011010011", "011010100", "011010101",
    "011010110", "011010111", "011011000", "011011001", "011011010", "011011011", "010011000", "010011001",
    "010011010", "011000", "010011011", "00000001000", "00000001100", "00000001101", "000000010010", "000000010011",
    "000000010100", "000000010101", "000000010110", "000000010111", "000000011100", "000000011101", "000000011110", "000000011111",
};
static const char *const black_codes[] = {
    "0000110111", "010", "11", "10", "011", "0011", "0010", "00011",
    "000101", "000100", "0000100", "0000101", "0000111", "00000100", "00000111", "000011000",
    "0000010111", "0000011000", "0000001000", "00001100111", "00001101000", "00001101100", "00000110111", "00000101000",
    "00000010111", "00000011000", "000011001010", "000011001011", "000011001100", "000011001101", "000001101000", "000001101001",
    "000001101010", "000001101011", "000011010010", "000011010011", "000011010100", "000011010101", "000011010110", "000011010111",
    "000001101100", "000001101101", "000011011010", "000011011011", "000001010100", "000001010101", "000001010110", "000001010111",
    "000001100100", "000001100101", "000001010010", "000001010011", "000000100100", "000000110111", "000000111000", "000000100111",
    "000000101000", "000001011000", "000001011001", "000000101011", "000000101100", "000001011010", "000001100110", "000001100111",
    "0000001111", "000011001000", "000011001001", "000001011011", "000000110011", "000000110100", "000000110101", "0000001101100",
    "0000001101101", "0000001001010", "0000001001011", "0000001001100", "0000001001101", "0000001110010", "0000001110011", "0000001110100",
    "0000001110101", "0000001110110", "0000001110111", "0000001010010", "0000001010011", "0000001010100", "0000001010101", "0000001011010",
    "0000001011011", "0000001100100", "0000001100101", "00000001000", "00000001100", "00000001101", "000000010010", "000000010011",
    "000000010100", "000000010101", "000000010110", "000000010111", "000000011100", "000000011101", "000000011110", "000000011111",
};

enum { RUN_BITS = 13, MODE_BITS = 10 };
enum { PASS = 4, HORIZONTAL, PADDING };
typedef struct { int16_t value; uint8_t length; } Code;
typedef struct {
    const uint8_t *next;
    const uint8_t *end;
    uint32_t buffer;
    unsigned bits;
} BitReader;

static Code run_tables[2][1 << RUN_BITS];
static Code mode_table[1 << MODE_BITS];

static void add_code(Code *table, unsigned bits, const char *word, int value)
{
    unsigned prefix = 0;
    unsigned length = 0;
    for (; *word; ++word, ++length)
        prefix = (prefix << 1) | (*word == '1');

    unsigned shift = bits - length;
    for (unsigned i = prefix << shift; i < (prefix + 1) << shift; ++i)
        table[i] = (Code){value, length};
}

void pdg_init(void)
{
    for (unsigned i = 0; i < sizeof(white_codes) / sizeof(*white_codes); ++i) {
        int run = i < 64 ? (int)i : ((int)i - 63) * 64;
        add_code(run_tables[0], RUN_BITS, white_codes[i], run);
        add_code(run_tables[1], RUN_BITS, black_codes[i], run);
    }

    add_code(mode_table, MODE_BITS, "1", 0);
    add_code(mode_table, MODE_BITS, "011", 1);
    add_code(mode_table, MODE_BITS, "010", -1);
    add_code(mode_table, MODE_BITS, "000011", 2);
    add_code(mode_table, MODE_BITS, "000010", -2);
    add_code(mode_table, MODE_BITS, "0000011", 3);
    add_code(mode_table, MODE_BITS, "0000010", -3);
    add_code(mode_table, MODE_BITS, "0001", PASS);
    add_code(mode_table, MODE_BITS, "001", HORIZONTAL);
    add_code(mode_table, MODE_BITS, "0000000", PADDING);
    add_code(mode_table, MODE_BITS, "00000010", PADDING);
    add_code(mode_table, MODE_BITS, "0000001111", PADDING);
}

static Code read_code(BitReader *reader, const Code *table, unsigned bits)
{
    while (reader->bits < bits && reader->next != reader->end) {
        reader->buffer = (reader->buffer << 8) | *reader->next++;
        reader->bits += 8;
    }

    unsigned index = reader->bits >= bits
        ? reader->buffer >> (reader->bits - bits)
        : reader->buffer << (bits - reader->bits);
    Code code = table[index & ((1u << bits) - 1)];
    if (code.length > reader->bits)
        return (Code){0, 0};

    reader->bits -= code.length;
    return code;
}

static int read_run(BitReader *reader, int color, int limit)
{
    int run = 0;
    Code code;
    do {
        code = read_code(reader, run_tables[color], RUN_BITS);
        run += code.value;
        if (!code.length || run > limit)
            return -1;
    } while (code.value >= 64);
    return run;
}

static void fill_span(uint8_t *row, int start, int end)
{
    while (start < end && start % 8) {
        row[start / 8] |= 0x80 >> (start % 8);
        ++start;
    }
    if (start + 8 <= end) {
        int bytes = (end - start) / 8;
        memset(row + start / 8, 0xff, (size_t)bytes);
        start += bytes * 8;
    }
    while (start < end) {
        row[start / 8] |= 0x80 >> (start % 8);
        ++start;
    }
}

// PDG starts with an inverted reference line and advances a change index
// after each vertical code. A standard TIFF Group 4 reader loses alignment.
int pdg_bitmap(const uint8_t *data, size_t size, int width, int height, uint8_t *output)
{
    int capacity = width + 16;
    int *changes = malloc(2 * (size_t)capacity * sizeof(*changes));
    if (!changes)
        return -1;

    int *previous = changes;
    int *current = changes + capacity;
    previous[0] = 0;
    previous[1] = width;
    int previous_count = 2;
    int stride = (width + 7) / 8;
    BitReader reader = {data, data + size, 0, 0};

    for (int y = 0; y < height; ++y) {
        int position = 0;
        int ref = 0;
        int color = 0;
        int count = 0;
        while (position < width) {
            Code mode = read_code(&reader, mode_table, MODE_BITS);
            if (!mode.length || count + 2 > capacity) {
                free(changes);
                return y + 1;
            }
            if (mode.value == PASS) {
                ++ref;
                position = ref < previous_count ? previous[ref] : width;
                ++ref;
            } else if (mode.value == HORIZONTAL) {
                int first = read_run(&reader, !color, width + 16);
                int second = read_run(&reader, color, width + 16);
                if (first < 0 || second < 0) {
                    free(changes);
                    return y + 1;
                }
                position += first;
                current[count++] = position;
                position += second;
                current[count++] = position;
                while (ref < previous_count && previous[ref] <= position)
                    ref += 2;
            } else if (mode.value != PADDING) {
                int reference = ref < previous_count ? previous[ref] : width;
                position = reference + mode.value;
                if (position < 0)
                    position = 0;
                current[count++] = position;
                ++ref;
                color = !color;
            }
        }

        uint8_t *row = output + (size_t)y * stride;
        memset(row, 0, (size_t)stride);
        int start = 0;
        for (int i = 0; i < count; ++i) {
            int end = current[i] < width ? current[i] : width;
            if (i % 2 == 0)
                fill_span(row, start, end);
            start = end;
        }

        int *temp = previous;
        previous = current;
        current = temp;
        previous_count = count;
    }

    free(changes);
    return 0;
}

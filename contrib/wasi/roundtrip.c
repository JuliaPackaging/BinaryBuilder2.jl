#include <png.h>
#include <string.h>
#include <zlib.h>

#ifndef __wasi__
#error Expected a WASI compiler
#endif
_Static_assert(sizeof(void *) * 8 == BITS, "wrong target width");

int main(void)
{
    const unsigned char pixels[] = {1, 2, 3, 255, 255, 128, 64, 127};
    unsigned char encoded[1024], decoded[sizeof pixels];
    png_alloc_size_t size = sizeof encoded;
    png_image image = {.version = PNG_IMAGE_VERSION, .width = 2,
                       .height = 1, .format = PNG_FORMAT_RGBA};
    if (crc32(0, (const Bytef *)"123456789", 9) != 0xcbf43926UL)
        return 1;
    if (!png_image_write_to_memory(&image, encoded, &size, 0, pixels, 0, NULL))
        return 2;
    image = (png_image){.version = PNG_IMAGE_VERSION};
    if (!png_image_begin_read_from_memory(&image, encoded, size))
        return 3;
    if (image.width != 2 || image.height != 1)
        return 4;
    image.format = PNG_FORMAT_RGBA;
    if (!png_image_finish_read(&image, NULL, decoded, 0, NULL))
        return 5;
    return memcmp(pixels, decoded, sizeof pixels) != 0;
}

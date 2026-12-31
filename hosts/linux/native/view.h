#pragma once
#include <stddef.h>
#include <stdint.h>
/* Turns the other computer's video into BGRX pictures, on the GPU if it can. */
typedef struct bubble_view bubble_view;
typedef void (*bubble_picture)(void *user, const uint8_t *pixels, size_t stride, uint32_t width, uint32_t height);
bubble_view *bubble_view_open(int hevc, int software);
/* 0 if the frame couldn't be used and a whole picture is needed. */
int bubble_view_decode(bubble_view *, const uint8_t *data, size_t size, bubble_picture, void *user);
int bubble_view_is_hardware(bubble_view *);
void bubble_view_close(bubble_view *);

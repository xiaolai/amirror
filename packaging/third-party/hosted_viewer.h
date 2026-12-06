#ifndef AMIRROR_HOSTED_VIEWER_H
#define AMIRROR_HOSTED_VIEWER_H

#include <stdbool.h>
#include <stdint.h>

#include <SDL3/SDL.h>

struct sc_screen;
struct sc_host_viewer;

bool sc_host_viewer_requested(void);
bool sc_host_viewer_prepare(void);
void sc_host_viewer_close_pending(void);
struct sc_host_viewer *sc_host_viewer_create(void);
void sc_host_viewer_destroy(struct sc_host_viewer *host);
void sc_host_viewer_frame(struct sc_host_viewer *host, SDL_Renderer *renderer);
bool sc_host_viewer_begin_frame(struct sc_host_viewer *host, SDL_Renderer *renderer,
                                int width, int height);
void sc_host_viewer_receive(struct sc_host_viewer *host, void *packet,
                            struct sc_screen *screen);

#endif

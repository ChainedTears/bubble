"""A stand-in for a game that turns with the mouse: adds up the movement SDL reports while the pointer is locked."""
import ctypes, time
sdl = ctypes.CDLL("libSDL2-2.0.so.0")
sdl.SDL_CreateWindow.restype = ctypes.c_void_p
sdl.SDL_CreateRenderer.restype = ctypes.c_void_p
sdl.SDL_CreateRenderer.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_uint32]
sdl.SDL_RenderClear.argtypes = sdl.SDL_RenderPresent.argtypes = [ctypes.c_void_p]
sdl.SDL_Init(0x20)
w = sdl.SDL_CreateWindow(b"wayland-turning", 0, 0, 640, 400, 0x1001 | 0x4)  # full screen
r = sdl.SDL_CreateRenderer(w, -1, 1)
sdl.SDL_SetRelativeMouseMode(1)
x = y = 0
e = (ctypes.c_uint8 * 128)()
end = time.time() + 10
settled = time.time() + 2
while time.time() < end:
    while sdl.SDL_PollEvent(e):
        if int.from_bytes(bytes(e[0:4]), "little") == 0x400 and time.time() > settled:
            x += int.from_bytes(bytes(e[28:32]), "little", signed=True)
            y += int.from_bytes(bytes(e[32:36]), "little", signed=True)
    sdl.SDL_RenderClear(r); sdl.SDL_RenderPresent(r)
    time.sleep(0.004)
print("TURNED", x, y)

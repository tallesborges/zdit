package main

import NS "core:sys/darwin/Foundation"

// 512 px master; the Dock scales it down.
ICON_PNG := #load("icon.png")

// zdit runs as a bare binary with no bundle Info.plist, so the Dock icon is set at run time.
app_icon_set :: proc(app: ^NS.Application) {
	data := NS.Data.alloc()->initWithBytesNoCopy(ICON_PNG, false)
	defer data->release()
	image := msgSend(^NS.Image, NS.Image.alloc(), "initWithData:", data)
	if image == nil {
		return
	}
	msgSend(nil, app, "setApplicationIconImage:", image)
	image->release()
}

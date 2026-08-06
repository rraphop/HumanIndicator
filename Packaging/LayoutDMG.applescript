on run arguments
	if (count of arguments) is not 3 then error "사용법: LayoutDMG.applescript <마운트 경로> <앱 파일명> <응용 프로그램 링크명>"

	set mountPath to item 1 of arguments
	set applicationFileName to item 2 of arguments
	set applicationsLinkName to item 3 of arguments
	set volumeAlias to POSIX file mountPath as alias

	tell application "Finder"
		set installerDisk to disk of volumeAlias
		tell installerDisk
			open
			set installerWindow to container window
			set current view of installerWindow to icon view
			set toolbar visible of installerWindow to false
			set statusbar visible of installerWindow to false
			set pathbar visible of installerWindow to false
			set bounds of installerWindow to {120, 90, 880, 598}

			set viewOptions to the icon view options of installerWindow
			set arrangement of viewOptions to not arranged
			set icon size of viewOptions to 128
			set text size of viewOptions to 15
			set shows item info of viewOptions to false
			set shows icon preview of viewOptions to true
			set background picture of viewOptions to file ".background:installer-background.png"

			set position of item applicationFileName to {183, 296}
			set position of item applicationsLinkName to {577, 296}
			update without registering applications
			delay 2
			close installerWindow
			open
			delay 1
		end tell
	end tell
end run

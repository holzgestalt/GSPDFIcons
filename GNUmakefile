include $(GNUSTEP_MAKEFILES)/common.make

PACKAGE_NAME = GSPDFIcons
VERSION = 0.1

LIBRARY_NAME = libGSPDFIcons
libGSPDFIcons_OBJC_FILES = \
	Source/GSPDFParser.m \
	Source/GSPDFFunction.m \
	Source/GSPDFRenderer.m \
	Source/GSPDFIconImageRep.m
libGSPDFIcons_HEADER_FILES_DIR = Headers/GSPDFIcons
libGSPDFIcons_HEADER_FILES_INSTALL_DIR = GSPDFIcons
libGSPDFIcons_HEADER_FILES = GSPDFIconImageRep.h
libGSPDFIcons_INCLUDE_DIRS = -IHeaders -ISource
libGSPDFIcons_LIBRARIES_DEPEND_UPON = -lgnustep-gui $(FND_LIBS) $(OBJC_LIBS) -lz

TOOL_NAME = gspdficon-render
gspdficon-render_OBJC_FILES = Tools/gspdficon-render.m
gspdficon-render_INCLUDE_DIRS = -IHeaders
gspdficon-render_LIB_DIRS = -L$(GNUSTEP_OBJ_DIR)
gspdficon-render_TOOL_LIBS = -lGSPDFIcons -lgnustep-gui

ADDITIONAL_OBJCFLAGS += -fblocks -Wall -Wno-unused-function

include $(GNUSTEP_MAKEFILES)/library.make
include $(GNUSTEP_MAKEFILES)/tool.make

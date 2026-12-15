#!/bin/bash

set -ev

make DEFAULT_BASEDIR="/usr/share/urbanterror" USE_OPENAL=yes USE_OPENAL_DLOPEN=0 USE_CURL=1 USE_CURL_DLOPEN=0 USE_CODEC_VORBIS=1 -j 32

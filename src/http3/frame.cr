# HTTP/3 frames as defined in RFC 9114
#
# All HTTP/3 frames have the following format:
#   Frame Type (varint)
#   Frame Length (varint)
#   Frame Payload (variable length)

require "./varint"
require "./frames/frame_type"
require "./frames/frame"
require "./frames/data_frame"
require "./frames/headers_frame"
require "./frames/settings_frame"
require "./frames/goaway_frame"
require "./frames/push_frames"
require "./frames/origin_frame"
require "./frames/priority_frames"

//! Named layout and sizing tokens for `amirror-gtk` backed by Spina-generated scalar tokens.

use crate::spina_tokens;

pub const SPACE_2XS: i32 = 2;
pub const SPACE_SM: i32 = spina_tokens::space_px::SM as i32;
pub const SPACE_10: i32 = 10;
pub const SPACE_MD: i32 = spina_tokens::space_px::MD as i32;
pub const SPACE_LG: i32 = spina_tokens::space_px::LG as i32;
pub const SPACE_XL: i32 = spina_tokens::space_px::XL as i32;
pub const SPACE_STAGE_Y: i32 = spina_tokens::space_px::LG as i32;

pub const WINDOW_MIN_WIDTH: i32 = 360;
pub const WINDOW_MIN_HEIGHT: i32 = 420;
pub const VIEWPORT_WIDTH: i32 = 260;
pub const VIEWPORT_HEIGHT: i32 = 360;

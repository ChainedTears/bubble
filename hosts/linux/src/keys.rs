//! USB HID keyboard usages to Linux evdev key codes.
pub fn evdev(usage: u16) -> Option<u32> {
    const LETTERS: [u32; 26] = [30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44];
    // return esc backspace tab space - = [ ] \ (non-US #) ; ' ` , . / caps
    const MIDDLE: [u32; 18] = [28, 1, 14, 15, 57, 12, 13, 26, 27, 43, 43, 39, 40, 41, 51, 52, 53, 58];
    // print scroll pause insert home pageup delete end pagedown right left down up
    const NAVIGATION: [u32; 13] = [99, 70, 119, 110, 102, 104, 111, 107, 109, 106, 105, 108, 103];
    const MODIFIERS: [u32; 8] = [29, 42, 56, 125, 97, 54, 100, 126];
    let u = usage as usize;
    Some(match u {
        0x04..=0x1D => LETTERS[u - 0x04],
        0x1E..=0x27 => (u - 0x1E + 2) as u32, // 1...9, 0
        0x28..=0x39 => MIDDLE[u - 0x28],
        0x3A..=0x43 => (u - 0x3A + 59) as u32, // F1...F10
        0x44 => 87,
        0x45 => 88,
        0x46..=0x52 => NAVIGATION[u - 0x46],
        0xE0..=0xE7 => MODIFIERS[u - 0xE0],
        _ => return None,
    })
}

/// And back.
pub fn usage(evdev_code: u32) -> Option<u16> { (0x04..=0x31).chain(0x33..=0x52).chain(0xE0..=0xE7).find(|u| evdev(*u) == Some(evdev_code)) }

#[cfg(test)]
mod tests {
    #[test]
    fn spot_checks() {
        for (usage, code) in [(0x04, 30), (0x1D, 44), (0x1E, 2), (0x27, 11), (0x28, 28), (0x2C, 57), (0x39, 58), (0x43, 68), (0x4F, 106), (0x52, 103), (0xE3, 125)] {
            assert_eq!(super::evdev(usage), Some(code));
            assert_eq!(super::usage(code), Some(usage));
        }
        assert_eq!(super::evdev(0x03), None);
        assert_eq!(super::evdev(0xE8), None);
    }
}

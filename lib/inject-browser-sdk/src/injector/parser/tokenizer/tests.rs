use super::{Tokenizer, TokenizerMode};
use alloc::format;

fn check_split(input: &[u8], split: usize, mode: TokenizerMode) {
    let mut bulk = Tokenizer::new(0, mode);
    let mut scalar = bulk.clone();
    for chunk in [&input[..split], &input[split..]] {
        let mut bulk_index = 0;
        let mut scalar_index = 0;
        loop {
            let actual = bulk.next_event(chunk, &mut bulk_index);
            let expected = loop {
                let Some(&byte) = chunk.get(scalar_index) else {
                    break None;
                };
                if let Some(token) = scalar.step_token(byte, &mut scalar_index) {
                    break Some(token);
                }
            };
            assert_eq!(actual, expected, "{mode:?}, split at {split}");
            assert_eq!(bulk_index, scalar_index, "{mode:?}, split at {split}");
            assert_eq!(bulk, scalar, "{mode:?}, split at {split}");
            if actual.is_none() {
                break;
            }
        }
        bulk.offset += chunk.len();
        scalar.offset += chunk.len();
    }
}

#[test]
fn bulk_matches_byte_steps_at_every_split() {
    let long = "aBc>!&".repeat(32);
    let name = "LongName".repeat(16);
    let tags = format!("<{name} {name}={name} title='{long}' data=\"{long}\"></{name}>");
    let script = format!("<script>{long}<!---script>{long}<ScRiPt>{long}</script>--></script >");
    let markup = format!("<!DOCTYPE html {name}><!--{name}--!><template>{long}</template>");
    let data = format!(
        "\u{feff}{}x<html lang='{long}' amp><plaintext>{long}",
        " \t\n".repeat(32)
    );
    for input in [
        tags.as_bytes(),
        script.as_bytes(),
        markup.as_bytes(),
        data.as_bytes(),
        b"\xef\xbb<head>&#x20; &Tab;<![CDATA[<title></title>",
        b"<style>x-<a</STYLE/><script><!--></script><head>",
    ] {
        for mode in [
            TokenizerMode::HeadScan,
            TokenizerMode::HeadWalk,
            TokenizerMode::Prescan,
        ] {
            for split in 0..=input.len() {
                check_split(input, split, mode);
            }
        }
    }
}

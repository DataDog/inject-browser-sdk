// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

use super::super::DOCUMENT_CHARSET_SCAN_LIMIT;
use super::*;
use alloc::string::String;
use alloc::vec::Vec;

#[test]
fn meta_with_charset() {
    test_injector(
        "<html><head><meta charset='utf-8'></head></html>",
        "<html><head><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn meta_with_http_equiv_content_type() {
    test_injector(
        "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8'></head></html>",
        "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn spaces_around_attribute_equal_sign() {
    test_injector(
        "<html><head><meta charset = 'utf-8'></head></html>",
        "<html><head><meta charset = 'utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn unquoted_attribute_value() {
    test_injector(
        "<html><head><meta charset=utf-8></head></html>",
        "<html><head><meta charset=utf-8>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn meta_without_encoding_declaration_does_not_hide_a_later_one() {
    // Attributes that merely contain 'charset', and `http-equiv` values other than
    // 'content-type', are not encoding declarations: the snippet must still land after the
    // actual one.
    test_injector(
        "<html><head><meta data-charset='x'><meta charset='utf-8'></head></html>",
        "<html><head><meta data-charset='x'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><meta http-equiv='refresh' content='0'><meta charset='utf-8'></head></html>",
        "<html><head><meta http-equiv='refresh' content='0'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn meta_declaring_no_encoding_does_not_hide_a_later_one() {
    // An empty `charset`, and a `http-equiv='content-type'` whose `content` carries no charset
    // parameter, give the browser no encoding: it keeps looking, and so must the snippet.
    test_injector(
        "<html><head><meta charset=''><meta charset='utf-8'></head></html>",
        "<html><head><meta charset=''><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><meta http-equiv='content-type' content='text/html'><meta charset='utf-8'></head></html>",
        "<html><head><meta http-equiv='content-type' content='text/html'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><meta http-equiv='content-type'><meta charset='utf-8'></head></html>",
        "<html><head><meta http-equiv='content-type'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn meta_with_unknown_charset_does_not_hide_a_later_one() {
    // A label the browser cannot resolve to an encoding leaves its prescan looking for the real
    // declaration, so injecting after it would push that declaration out of the window.
    test_injector(
        "<html><head><meta charset='bogus'><meta charset='utf-8'></head></html>",
        "<html><head><meta charset='bogus'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><meta http-equiv='content-type' content='text/html; charset=bogus'><meta charset='utf-8'></head></html>",
        "<html><head><meta http-equiv='content-type' content='text/html; charset=bogus'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn unusual_but_valid_encoding_labels_are_declarations() {
    // The label set is the WHATWG one, not just 'utf-8': matching is case insensitive and
    // surrounding whitespace is trimmed.
    for label in [
        "iso-8859-1",
        "latin1",
        "csisolatin1",
        "x-user-defined",
        "UTF-8",
        "  uTf-8\n",
        "windows-1252",
        "Shift_JIS",
    ] {
        test_injector(
            &alloc::format!("<html><head><meta charset='{label}'></head></html>"),
            &alloc::format!("<html><head><meta charset='{label}'>{{{{SNIPPET}}}}</head></html>"),
        );
    }
}

#[test]
fn content_type_charset_parameter() {
    // The `content` attribute may be written before `http-equiv`, and the charset parameter may
    // be quoted.
    test_injector(
        "<html><head><meta content='text/html; charset=utf-8' http-equiv='Content-Type'></head></html>",
        "<html><head><meta content='text/html; charset=utf-8' http-equiv='Content-Type'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><meta http-equiv='content-type' content=\"text/html; charset='utf-8'\"></head></html>",
        "<html><head><meta http-equiv='content-type' content=\"text/html; charset='utf-8'\">{{SNIPPET}}</head></html>",
    );
    // A `content` mentioning 'charset' without a value declares nothing: the snippet need not
    // stay behind it.
    test_injector(
        "<html><head><meta http-equiv='content-type' content='text/html; charset='></head></html>",
        "<html><head>{{SNIPPET}}<meta http-equiv='content-type' content='text/html; charset='></head></html>",
    );
}

#[test]
fn attribute_order_decides_which_one_declares_the_encoding() {
    // The prescan reads the attributes in source order, and a `charset` naming no known encoding
    // discards the encoding the `content` value provided rather than falling back to it. The
    // browser goes on looking, so the snippet stays behind the declaration that follows.
    test_injector(
        "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8' charset='bogus'><meta charset='utf-8'></head></html>",
        "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8' charset='bogus'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // Written first, a bogus `charset` keeps the `content` value from providing one at all.
    test_injector(
        "<html><head><meta charset='bogus' http-equiv='content-type' content='text/html; charset=utf-8'><meta charset='utf-8'></head></html>",
        "<html><head><meta charset='bogus' http-equiv='content-type' content='text/html; charset=utf-8'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // A duplicate attribute is dropped, so the first `charset` is the one that counts, whether it
    // is the valid one or the bogus one.
    test_injector(
        "<html><head><meta charset='utf-8' charset='bogus'></head></html>",
        "<html><head><meta charset='utf-8' charset='bogus'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><meta charset='bogus' charset='utf-8'><meta charset='utf-8'></head></html>",
        "<html><head><meta charset='bogus' charset='utf-8'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // A `content` written before the `http-equiv` naming the pragma still declares the encoding.
    test_injector(
        "<html><head><meta content='text/html; charset=utf-8' http-equiv='content-type'></head></html>",
        "<html><head><meta content='text/html; charset=utf-8' http-equiv='content-type'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn inert_elements_are_not_injection_points() {
    // A script injected inside a `noscript` or a `template` would never run, but the encoding
    // prescan does honour a declaration written there, so the snippet goes after the element.
    test_injector(
        "<html><head><noscript><meta charset='utf-8'></noscript></head></html>",
        "<html><head><noscript><meta charset='utf-8'></noscript>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><template><meta charset='utf-8'></template></head></html>",
        "<html><head><template><meta charset='utf-8'></template>{{SNIPPET}}</head></html>",
    );
    // Without an encoding declaration inside, the earlier injection point still stands.
    test_injector(
        "<html><head><noscript><link rel='stylesheet' href='x.css'></noscript></head></html>",
        "<html><head>{{SNIPPET}}<noscript><link rel='stylesheet' href='x.css'></noscript></head></html>",
    );
    // Templates nest, so the outer closing tag is the one that ends the element.
    test_injector(
        "<html><head><template><template><meta charset='utf-8'></template></template></head></html>",
        "<html><head><template><template><meta charset='utf-8'></template></template>{{SNIPPET}}</head></html>",
    );
    // A declaration that follows the inert element is still the one to stay behind.
    test_injector(
        "<html><head><noscript><p>x</p></noscript><meta charset='utf-8'></head></html>",
        "<html><head><noscript><p>x</p></noscript><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn noframes_is_an_inert_element() {
    // `noframes` holds raw text, so the snippet cannot go inside it, but the encoding prescan
    // still honours a declaration written there.
    test_injector(
        "<html><head><noframes><meta charset='utf-8'></noframes></head></html>",
        "<html><head><noframes><meta charset='utf-8'></noframes>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><noframes>no frames here</noframes></head></html>",
        "<html><head>{{SNIPPET}}<noframes>no frames here</noframes></head></html>",
    );
}

#[test]
fn noembed_is_an_inert_element() {
    // `noembed` holds raw text, and its content is only shown by a browser that cannot embed, so
    // the snippet cannot go inside it; the encoding prescan still honours a declaration there.
    // The head cannot hold one, so the declaration within is out of the head.
    test_injector(
        "<html><head><noembed><meta charset='utf-8'></noembed></head></html>",
        "<html><head><noembed><meta charset='utf-8'></noembed></head></html>",
    );
    test_injector(
        "<html><head></head><body><noembed><meta charset=utf-8></noembed>",
        "<html><head></head><body><noembed><meta charset=utf-8></noembed>",
    );
    test_injector(
        "<html><head><noembed>no embed here</noembed></head></html>",
        "<html><head>{{SNIPPET}}<noembed>no embed here</noembed></head></html>",
    );
}

#[test]
fn literal_template_closing_tag_does_not_end_the_element() {
    // A `</template>` written within an attribute value or a raw text element is not markup, so
    // the outer one is the one that ends the element. Injecting at the literal occurrence would
    // land the snippet inside the attribute value or the script.
    test_injector(
        "<html><head><template><meta charset='utf-8'><div data-x=\"</template>\"></div></template></head></html>",
        "<html><head><template><meta charset='utf-8'><div data-x=\"</template>\"></div></template>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><template><meta charset='utf-8'><script>var x = \"</template>\";</script></template></head></html>",
        "<html><head><template><meta charset='utf-8'><script>var x = \"</template>\";</script></template>{{SNIPPET}}</head></html>",
    );
    // `noscript`, `noframes` and `noembed` hold raw text within a template as well, so a
    // `</template>` written in one of them is text too.
    test_injector(
        "<html><head><template><meta charset='utf-8'><noscript></template></noscript></template></head></html>",
        "<html><head><template><meta charset='utf-8'><noscript></template></noscript></template>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><template><meta charset='utf-8'><noembed></template></noembed></template></head></html>",
        "<html><head><template><meta charset='utf-8'><noembed></template></noembed></template>{{SNIPPET}}</head></html>",
    );
    // A nested template does pair up: its closing tag is markup, not text.
    test_injector(
        "<html><head><template><meta charset='utf-8'><template></template></template></head></html>",
        "<html><head><template><meta charset='utf-8'><template></template></template>{{SNIPPET}}</head></html>",
    );
    // A stray `<` within the template is text, and must not swallow the real closing tag.
    test_injector(
        "<html><head><template><meta charset='utf-8'>a < b</template></head></html>",
        "<html><head><template><meta charset='utf-8'>a < b</template>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn unterminated_inert_element() {
    // The closing tag being absent does not tell an unclosed element apart from one closing past
    // the end of the buffer: with an encoding declaration in the part we can see, there is no
    // point we can prove valid, so we decline rather than inject before that declaration.
    test_injector(
        "<html><head><template><meta charset='utf-8'>",
        "<html><head><template><meta charset='utf-8'>",
    );
    // Without a declaration inside, everything following is inert either way, so the point found
    // before the element still stands.
    test_injector(
        "<html><head><template><p>x</p>",
        "<html><head>{{SNIPPET}}<template><p>x</p>",
    );
    test_injector("<html><noscript><head>", "<html><noscript><head>");
}

#[test]
fn several_tags_before_the_encoding_declaration() {
    test_injector(
        "<html><head><meta name='x'><meta name='y'><meta charset='utf-8'></head></html>",
        "<html><head><meta name='x'><meta name='y'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn greater_than_in_quoted_attribute_value() {
    // The '>' inside the attribute value does not close the tag, so the snippet must not be
    // inserted within the value.
    test_injector(
        "<html><head data-x='>'><meta charset='utf-8' data-y='>'></head></html>",
        "<html><head data-x='>'><meta charset='utf-8' data-y='>'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head data-x='>'><meta http-equiv=X-UA-Compatible content='>'></head></html>",
        "<html><head data-x='>'><meta http-equiv=X-UA-Compatible content='>'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn a_quote_outside_an_attribute_value_does_not_quote_anything() {
    // The tokenizer opens a quoted value only right after an attribute's `=`. Elsewhere a quote
    // is a parse error it keeps as an ordinary character, so these tags end at their first `>`
    // and the `<plaintext>` that follows is a real tag: reading to the matching quote instead
    // would hand out a point past it, where the snippet is displayed rather than run.
    test_injector(
        "<html><head '><plaintext>'></head></html>",
        "<html><head '>{{SNIPPET}}<plaintext>'></head></html>",
    );
    // Same for a quote written within an unquoted value, and for one in a tag name.
    test_injector(
        "<html><head data-x=a'><plaintext>'></head></html>",
        "<html><head data-x=a'>{{SNIPPET}}<plaintext>'></head></html>",
    );
    // A quote in an attribute name is an ordinary character too, so the tag ends at the first
    // `>` and the meta tag written after it is markup the snippet goes after.
    test_injector(
        "<html><head><link data'><meta charset=utf-8>'></head></html>",
        "<html><head><link data'><meta charset=utf-8>{{SNIPPET}}'></head></html>",
    );
    // A quote in a tag name as well: the tag is one the head cannot hold, and the declaration
    // that follows it is out of the head, so injection is declined.
    test_injector(
        "<html><head><p'><meta charset=utf-8>'></head></html>",
        "<html><head><p'><meta charset=utf-8>'></head></html>",
    );
    // A value quoted the usual way still hides the `>` it holds, whitespace around the `=`
    // included.
    test_injector(
        "<html><head data-x = '>'><meta charset='utf-8'></head></html>",
        "<html><head data-x = '>'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn a_slash_between_attributes_starts_a_new_one() {
    test_injector(
        "<html><head><meta /=\"x><meta charset=utf-8>\"></head>",
        "<html><head><meta /=\"x><meta charset=utf-8>{{SNIPPET}}\"></head>",
    );
}

#[test]
fn an_equals_sign_starting_an_attribute_name_is_part_of_it() {
    // The `"` after it is part of the name too: the attributes that follow are attributes.
    test_injector(
        "<html><head><meta charset=utf-8><meta /=\"  x http-equiv=X-UA-Compatible content=IE=edge>\"></head>",
        "<html><head><meta charset=utf-8><meta /=\"  x http-equiv=X-UA-Compatible content=IE=edge>{{SNIPPET}}\"></head>",
    );
    test_injector(
        "<html><head><meta /=\"  charset=utf-8>\"></head>",
        "<html><head><meta /=\"  charset=utf-8>{{SNIPPET}}\"></head>",
    );
}

#[test]
fn a_quote_in_an_end_tag_name_does_not_quote_anything() {
    test_injector(
        "<html><head><template></a=\"b><meta charset=utf-8></template><meta charset=utf-8>\"</head>",
        "<html><head><template></a=\"b><meta charset=utf-8></template><meta charset=utf-8>{{SNIPPET}}\"</head>",
    );
}

#[test]
fn head_with_no_meta_tag() {
    test_injector(
        "<html><head></head></html>",
        "<html><head>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn head_with_non_encoding_meta() {
    test_injector(
        "<html><head><meta foo='something'></head></html>",
        "<html><head>{{SNIPPET}}<meta foo='something'></head></html>",
    )
}

#[test]
fn before_metas_it_need_not_stay_behind() {
    // SEO, Open Graph, viewport, the tracer's metas, a report-only policy (ignored in a meta),
    // and `http-equiv` values other than the three that matter: none of them hold the snippet
    // back.
    for meta in [
        "<meta name=description content=x>",
        "<meta property='og:title' content=x>",
        "<meta name=viewport content='width=device-width'>",
        "<meta http-equiv=Content-Security-Policy-Report-Only content=\"script-src 'self'\">",
        "<meta name=content-security-policy content=x>",
        "<meta name=dd-trace-id content=123><meta name=dd-trace-time content=456>",
        "<meta http-equiv=refresh content=0>",
        "<meta data-charset=utf-8>",
        "<meta name=x-ua-compatible content=IE=edge>",
    ] {
        test_injector(
            &alloc::format!("<html><head>{meta}<title>t</title></head>"),
            &alloc::format!("<html><head>{{{{SNIPPET}}}}{meta}<title>t</title></head>"),
        );
        test_injector(
            &alloc::format!("<html><head><meta charset=utf-8>{meta}</head>"),
            &alloc::format!("<html><head><meta charset=utf-8>{{{{SNIPPET}}}}{meta}</head>"),
        );
    }
}

#[test]
fn stops_at_text() {
    // Text closes the head: a meta past it is in the body, and holds nothing back.
    test_injector(
        "<html><head><title>t</title>stray<meta http-equiv=X-UA-Compatible content=IE=edge></head>",
        "<html><head>{{SNIPPET}}<title>t</title>stray<meta http-equiv=X-UA-Compatible content=IE=edge></head>",
    );
    test_injector(
        "<html><head>><meta http-equiv=Content-Security-Policy content=x></head>",
        "<html><head>{{SNIPPET}}><meta http-equiv=Content-Security-Policy content=x></head>",
    );
    // Whitespace does not, nor a character reference to it.
    test_injector(
        "<html><head>\n &#32;&Tab;<meta http-equiv=X-UA-Compatible content=IE=edge></head>",
        "<html><head>\n &#32;&Tab;<meta http-equiv=X-UA-Compatible content=IE=edge>{{SNIPPET}}</head>",
    );
    // An encoding declaration past it, which the prescan still honours: declined, as past a tag
    // the head cannot hold.
    test_injector(
        "<html><head>&nbsp;<meta charset=utf-8></head>",
        "<html><head>&nbsp;<meta charset=utf-8></head>",
    );
}

#[test]
fn past_head_and_html_start_tags_within_the_head() {
    // The browser ignores the one, merges the other into the root: the head goes on.
    test_injector(
        "<html><head><head><meta charset=utf-8></head>",
        "<html><head><head><meta charset=utf-8>{{SNIPPET}}</head>",
    );
    test_injector(
        "<html><head><html lang=en><meta charset=utf-8><title>t</title></head>",
        "<html><head><html lang=en><meta charset=utf-8>{{SNIPPET}}<title>t</title></head>",
    );
}

#[test]
fn after_a_content_security_policy_meta() {
    // The policy only governs what follows it: the snippet goes under it, not ahead of it.
    test_injector(
        "<html><head><meta http-equiv=Content-Security-Policy content=\"script-src 'self'\"><title>t</title></head>",
        "<html><head><meta http-equiv=Content-Security-Policy content=\"script-src 'self'\">{{SNIPPET}}<title>t</title></head>",
    );
    // After the last of the metas to stay behind, whichever comes first.
    test_injector(
        "<html><head><meta charset=utf-8><meta http-equiv=content-security-policy content=x><meta name=a></head>",
        "<html><head><meta charset=utf-8><meta http-equiv=content-security-policy content=x>{{SNIPPET}}<meta name=a></head>",
    );
    test_injector(
        "<html><head><meta http-equiv=content-security-policy content=x><meta charset=utf-8><meta name=a></head>",
        "<html><head><meta http-equiv=content-security-policy content=x><meta charset=utf-8>{{SNIPPET}}<meta name=a></head>",
    );
    // Anywhere the walk reaches within the head, past other head elements.
    test_injector(
        "<html><head><title>t</title><link rel=icon><script>1</script><meta http-equiv=' CONTENT-security-POLICY ' content=x><style></style></head>",
        "<html><head><title>t</title><link rel=icon><script>1</script><meta http-equiv=' CONTENT-security-POLICY ' content=x>{{SNIPPET}}<style></style></head>",
    );
    // Spelled with character references, which the parser decodes in attribute values.
    test_injector(
        "<html><head><meta http-equiv=\"Content-Security-Polic&#121;\" content=x><title>t</title></head>",
        "<html><head><meta http-equiv=\"Content-Security-Polic&#121;\" content=x>{{SNIPPET}}<title>t</title></head>",
    );
    test_injector(
        "<html><head><meta http-equiv='&#x43;ontent-Security-Policy&Tab;' content=x></head>",
        "<html><head><meta http-equiv='&#x43;ontent-Security-Policy&Tab;' content=x>{{SNIPPET}}</head>",
    );
    test_injector(
        "<html><head><meta http-equiv='Content-Security-Polic&#200;' content=x></head>",
        "<html><head>{{SNIPPET}}<meta http-equiv='Content-Security-Polic&#200;' content=x></head>",
    );
    // After a `/`, which the tokenizer skips between attributes.
    test_injector(
        "<html><head><meta /http-equiv=\"Content-Security-Policy\" content=x><title>t</title></head>",
        "<html><head><meta /http-equiv=\"Content-Security-Policy\" content=x>{{SNIPPET}}<title>t</title></head>",
    );
    // Written in a comment or a raw text element, it is no tag.
    test_injector(
        "<html><head><!-- <meta http-equiv=content-security-policy> --><script>'<meta http-equiv=content-security-policy>'</script></head>",
        "<html><head>{{SNIPPET}}<!-- <meta http-equiv=content-security-policy> --><script>'<meta http-equiv=content-security-policy>'</script></head>",
    );
    // Opportunistic: one past where the walk stops is not seen, nothing is held back for it.
    test_injector(
        "<html><head><meta charset=utf-8></head><meta http-equiv=content-security-policy content=x>",
        "<html><head><meta charset=utf-8>{{SNIPPET}}</head><meta http-equiv=content-security-policy content=x>",
    );
    let padding = " ".repeat(DOCUMENT_CHARSET_SCAN_LIMIT);
    test_injector(
        &alloc::format!("<html><head><link rel=icon>{padding}<meta http-equiv=content-security-policy content=x></head>"),
        &alloc::format!("<html><head>{{{{SNIPPET}}}}<link rel=icon>{padding}<meta http-equiv=content-security-policy content=x></head>"),
    );
}

#[test]
fn attributes_after_a_slash() {
    // The tokenizer and the encoding prescan skip a `/` between attributes, and end a tag name
    // or an attribute name at one.
    test_injector(
        "<html><head><meta/charset=utf-8><title>t</title></head>",
        "<html><head><meta/charset=utf-8>{{SNIPPET}}<title>t</title></head>",
    );
    test_injector(
        "<html><head><meta name=a /charset=utf-8><title>t</title></head>",
        "<html><head><meta name=a /charset=utf-8>{{SNIPPET}}<title>t</title></head>",
    );
    test_injector(
        "<html><head><meta / / http-equiv=x-ua-compatible content=IE=edge><title>t</title></head>",
        "<html><head><meta / / http-equiv=x-ua-compatible content=IE=edge>{{SNIPPET}}<title>t</title></head>",
    );
}

#[test]
fn after_an_x_ua_compatible_meta() {
    test_injector(
        "<html><head><meta http-equiv='X-UA-Compatible' content='IE=edge'><meta name=a></head>",
        "<html><head><meta http-equiv='X-UA-Compatible' content='IE=edge'>{{SNIPPET}}<meta name=a></head>",
    );
    // Matched case insensitively, surrounding whitespace trimmed, the first `http-equiv` being
    // the one that counts.
    test_injector(
        "<html><head><META HTTP-EQUIV=' x-ua-COMPATIBLE\n' CONTENT=IE=edge></head>",
        "<html><head><META HTTP-EQUIV=' x-ua-COMPATIBLE\n' CONTENT=IE=edge>{{SNIPPET}}</head>",
    );
    test_injector(
        "<html><head><meta http-equiv=refresh http-equiv=x-ua-compatible></head>",
        "<html><head>{{SNIPPET}}<meta http-equiv=refresh http-equiv=x-ua-compatible></head>",
    );
    test_injector(
        "<html><head><meta http-equiv=x-ua-compatible http-equiv=refresh></head>",
        "<html><head><meta http-equiv=x-ua-compatible http-equiv=refresh>{{SNIPPET}}</head>",
    );
    // Written in a comment, a raw text element or an attribute value, it is no tag.
    test_injector(
        "<html><head><!-- <meta http-equiv=x-ua-compatible> --><script>'<meta http-equiv=x-ua-compatible>'</script><link href='<meta http-equiv=x-ua-compatible>'></head>",
        "<html><head>{{SNIPPET}}<!-- <meta http-equiv=x-ua-compatible> --><script>'<meta http-equiv=x-ua-compatible>'</script><link href='<meta http-equiv=x-ua-compatible>'></head>",
    );
}

#[test]
fn after_the_last_relevant_meta_tag() {
    test_injector(
        "<html><head><meta charset='utf-8'><meta http-equiv='...'></head></html>",
        "<html><head><meta charset='utf-8'>{{SNIPPET}}<meta http-equiv='...'></head></html>",
    );
    test_injector(
        "<html><head><title>t</title><meta charset=utf-8><link rel=icon><script>1</script><meta http-equiv=x-ua-compatible content=IE=edge><meta name=b><style></style></head></html>",
        "<html><head><title>t</title><meta charset=utf-8><link rel=icon><script>1</script><meta http-equiv=x-ua-compatible content=IE=edge>{{SNIPPET}}<meta name=b><style></style></head></html>",
    );
    // The head only holds what the `in head` insertion mode keeps in it.
    test_injector(
        "<html><head><base href=/><basefont><bgsound><noframes></noframes><template></template><meta charset=utf-8></head></html>",
        "<html><head><base href=/><basefont><bgsound><noframes></noframes><template></template><meta charset=utf-8>{{SNIPPET}}</head></html>",
    );
    // End tags close nothing the walk cares about, but the head's own and the few the `in head`
    // insertion mode closes the head on.
    test_injector(
        "<html><head></p></meta><meta charset=utf-8></HEAD ><meta charset=utf-8>",
        "<html><head></p></meta><meta charset=utf-8>{{SNIPPET}}</HEAD ><meta charset=utf-8>",
    );
    for end_tag in ["</body>", "</html>", "</BR>"] {
        test_injector(
            &alloc::format!("<html><head><meta charset=utf-8>{end_tag}<meta charset=utf-8>"),
            &alloc::format!(
                "<html><head><meta charset=utf-8>{{{{SNIPPET}}}}{end_tag}<meta charset=utf-8>"
            ),
        );
    }
}

#[test]
fn stops_at_a_tag_the_head_cannot_hold() {
    for tag in [
        "<div>",
        "<body>",
        "<p>",
        "<svg>",
        "<textarea>",
        "<noembed>",
        "<iframe>",
        "<xmp>",
    ] {
        test_injector(
            &alloc::format!("<head><meta charset=utf-8>{tag}<meta charset=utf-8>"),
            &alloc::format!("<head><meta charset=utf-8>{{{{SNIPPET}}}}{tag}<meta charset=utf-8>"),
        );
    }
}

#[test]
fn declines_before_an_encoding_declaration_out_of_the_head() {
    test_injector(
        "<html><head></head><script></script><meta charset='utf-8'></html>",
        "<html><head></head><script></script><meta charset='utf-8'></html>",
    );
    test_injector(
        "<html><head><div><meta charset='utf-8'></html>",
        "<html><head><div><meta charset='utf-8'></html>",
    );
    // Not when the declaration was already read, whether it lies behind the point or not.
    test_injector(
        "<html><meta charset='utf-8'><head></head><meta charset='utf-8'></html>",
        "<html><meta charset='utf-8'><head>{{SNIPPET}}</head><meta charset='utf-8'></html>",
    );
    // Nor when what follows declares nothing.
    test_injector(
        "<html><head></head><meta charset='bogus'><meta name=a></html>",
        "<html><head>{{SNIPPET}}</head><meta charset='bogus'><meta name=a></html>",
    );
}

#[test]
fn unfinished_tags() {
    // A meta tag the document ends within is not one the snippet goes after.
    test_injector(
        "<html><head><meta charset=utf-8><meta http-equiv=x-ua-compatible",
        "<html><head><meta charset=utf-8>{{SNIPPET}}<meta http-equiv=x-ua-compatible",
    );
    // But injection is declined if what can be seen of it is a declaration: more data could
    // complete it.
    test_injector(
        "<html><head><meta name=a><meta charset=utf-8",
        "<html><head><meta name=a><meta charset=utf-8",
    );
}

#[test]
fn tags_within_raw_text_elements_are_not_markup() {
    // A tag written in a script or a stylesheet source is text: it opens no element, so the
    // `<head>` written after the script below is the one the snippet goes after.
    test_injector(
        "<html><script>const x = '<head>';</script><head></head></html>",
        "<html><script>const x = '<head>';</script><head>{{SNIPPET}}</head></html>",
    );
    // Without a declaration inside, the earlier injection point still stands, and the snippet
    // never lands within the text itself.
    test_injector(
        "<html><head><script>const x = 1;</script></head></html>",
        "<html><head>{{SNIPPET}}<script>const x = 1;</script></head></html>",
    );
    test_injector(
        "<html><head><title>A <b>title</b></title></head></html>",
        "<html><head>{{SNIPPET}}<title>A <b>title</b></title></head></html>",
    );
}

#[test]
fn declarations_within_raw_text_elements_are_honoured_by_the_prescan() {
    // A meta tag written in raw text declares no encoding for the tokenizer, but the prescan
    // reads the raw bytes and knows no raw text state, so it honours the declaration all the
    // same. The snippet cannot go within the text, so it goes after the element as a whole:
    // injecting before it could push the declaration out of the prescan window.
    test_injector(
        "<html><head><script>const x = '<meta charset=utf-8>';</script></head></html>",
        "<html><head><script>const x = '<meta charset=utf-8>';</script>{{SNIPPET}}</head></html>",
    );
    // The snippet goes after the last declaration all the same.
    test_injector(
        "<html><head><style>/* <meta charset=utf-8> */</style><meta charset='utf-8'></head></html>",
        "<html><head><style>/* <meta charset=utf-8> */</style><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // The closing tag is matched case insensitively and may carry trailing spaces.
    test_injector(
        "<html><head><SCRIPT><meta charset=utf-8></SCRIPT ><meta charset='utf-8'></head></html>",
        "<html><head><SCRIPT><meta charset=utf-8></SCRIPT ><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // The content of a title is text as well: a meta tag written there is displayed, not parsed,
    // and the prescan honours it nonetheless.
    test_injector(
        "<html><head><title>Using <meta charset=utf-8></title></head></html>",
        "<html><head><title>Using <meta charset=utf-8></title>{{SNIPPET}}</head></html>",
    );
    // An `xmp` holds raw text as well, but the head cannot hold one, so the declaration within is
    // out of the head and injection is declined.
    test_injector(
        "<html><head><xmp><meta charset=utf-8></xmp></head></html>",
        "<html><head><xmp><meta charset=utf-8></xmp></head></html>",
    );
    // A `</scriptfoo>` tag does not close the script element, so the declaration is still part of
    // its source.
    test_injector(
        "<html><head><script></scriptfoo><meta charset=utf-8></script></head></html>",
        "<html><head><script></scriptfoo><meta charset=utf-8></script>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn unterminated_raw_text_element() {
    // Everything following an unclosed script tag is script source, so the only valid injection
    // point left is the one found before it.
    test_injector(
        "<html><head><script>const x = 1;",
        "<html><head>{{SNIPPET}}<script>const x = 1;",
    );
    test_injector("<html><script><head>", "<html><script><head>");
    // Unless the source we can see holds a declaration the prescan would honour: there is no
    // point past the element to inject at, and the `<head>` point would push that declaration
    // further into the document, so early injection is declined.
    test_injector(
        "<html><head><script><meta charset=utf-8>",
        "<html><head><script><meta charset=utf-8>",
    );
}

#[test]
fn tags_within_comments_are_not_markup() {
    // A tag written in a comment is text: the snippet would never run there, and the encoding
    // prescan skips comments too, so a meta tag written in one is not a declaration.
    test_injector("<!--<html><head></head>-->", "<!--<html><head></head>-->");
    test_injector(
        "<html><head><!-- <meta charset=utf-8> --></head></html>",
        "<html><head>{{SNIPPET}}<!-- <meta charset=utf-8> --></head></html>",
    );
    // A '>' within the comment does not end it, so the meta tag that follows it is text as
    // well: the snippet stays behind the real declaration written after the comment.
    test_injector(
        "<html><head><!-- > <meta charset=utf-8> --><meta charset='utf-8'></head></html>",
        "<html><head><!-- > <meta charset=utf-8> --><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><!-- > <meta charset=utf-8> --></head></html>",
        "<html><head>{{SNIPPET}}<!-- > <meta charset=utf-8> --></head></html>",
    );
    // An unclosed comment swallows everything that follows, so only the point found before it
    // stands.
    test_injector(
        "<html><head><!-- <meta charset=utf-8>",
        "<html><head>{{SNIPPET}}<!-- <meta charset=utf-8>",
    );
    test_injector("<!-- <head> -->", "<!-- <head> -->");
}

#[test]
fn comment_closed_by_a_bang_terminator() {
    // The tokenizer ends a comment on `--!>` too, so what follows one is markup: a meta tag the
    // snippet goes after.
    test_injector(
        "<html><head><!-- --!><meta charset=utf-8></head></html>",
        "<html><head><!-- --!><meta charset=utf-8>{{SNIPPET}}</head></html>",
    );
    // `--!` not followed by `>` does not end the comment.
    test_injector(
        "<html><head><!-- --!- <meta charset=utf-8> --><meta charset='utf-8'></head></html>",
        "<html><head><!-- --!- <meta charset=utf-8> --><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // The dashes of a `--!>` cannot be the ones of the opening `<!--`, so these are unterminated
    // comments and everything that follows them is comment text.
    test_injector(
        "<html><head><!--!><meta charset=utf-8>",
        "<html><head>{{SNIPPET}}<!--!><meta charset=utf-8>",
    );
    test_injector(
        "<html><head><!---!><meta charset=utf-8>",
        "<html><head>{{SNIPPET}}<!---!><meta charset=utf-8>",
    );
}

#[test]
fn bogus_comments_end_at_the_first_greater_than() {
    // A processing instruction is a bogus comment: it holds no attribute value, so the quoted `>`
    // ends it and the meta tag that follows is a real encoding declaration.
    test_injector(
        "<html><head><?x '><meta charset=windows-1252>'></head></html>",
        "<html><head><?x '><meta charset=windows-1252>{{SNIPPET}}'></head></html>",
    );
    // Same for a `<!` that opens neither a comment nor a doctype, and for a `</` that is not
    // followed by a tag name.
    test_injector(
        "<html><head><!x '><meta charset=utf-8>'></head></html>",
        "<html><head><!x '><meta charset=utf-8>{{SNIPPET}}'></head></html>",
    );
    test_injector(
        "<html><head></3 '><meta charset=utf-8>'></head></html>",
        "<html><head></3 '><meta charset=utf-8>{{SNIPPET}}'></head></html>",
    );
    // A doctype ends at its first `>` as well, quoted or not, so the `<head>` after one is found.
    // What follows it, `">`, is text then, which starts the body: no `<head>` counts past it.
    test_injector(
        "<!DOCTYPE html SYSTEM \"x>\"><html><head></head></html>",
        "<!DOCTYPE html SYSTEM \"x>\"><html><head></head></html>",
    );
    // A `>` written within a quoted identifier ends the doctype where it stands: the tokenizer
    // emits the token there, so what follows is markup rather than the rest of the identifier.
    test_injector(
        "<!DOCTYPE html SYSTEM \"x><head>\"></head>",
        "<!DOCTYPE html SYSTEM \"x><head>{{SNIPPET}}\"></head>",
    );
}

#[test]
fn cdata_sections_are_not_scanned() {
    // `<![CDATA[` runs to `]]>` in foreign content and ends at the first `>` anywhere else. Which
    // one it is cannot be told without tracking foreign content, so the scan stops and the point
    // found before it stands rather than risking a snippet inside CDATA text.
    test_injector(
        "<html><head><svg><![CDATA[x]]></svg></head></html>",
        "<html><head>{{SNIPPET}}<svg><![CDATA[x]]></svg></head></html>",
    );
    // The prescan ends its `<!` skip at the first `>` and reads what follows as markup, so it
    // honours a declaration written past that `>` whichever way the section ends. There is no
    // point past the section to inject at, and the `<head>` point would push that declaration
    // further into the document, so early injection is declined.
    test_injector(
        "<html><head><svg><![CDATA[x > <meta charset=utf-8>]]></svg></head></html>",
        "<html><head><svg><![CDATA[x > <meta charset=utf-8>]]></svg></head></html>",
    );
    // A declaration written before the section is still the one to stay behind.
    test_injector(
        "<html><head><meta charset='utf-8'><svg><![CDATA[x]]></svg></head></html>",
        "<html><head><meta charset='utf-8'>{{SNIPPET}}<svg><![CDATA[x]]></svg></head></html>",
    );
    test_injector(
        "<html><svg><![CDATA[<head>]]>",
        "<html><svg><![CDATA[<head>]]>",
    );
}

#[test]
fn double_escaped_script_content() {
    // A `</script>` read while the script is double escaped only leaves that state: the element
    // stays open, so the meta tag that follows is script source rather than a declaration. The
    // prescan skips it too, as the `<!--` it opens is never closed, so the declaration written
    // after the element is the one the snippet stays behind.
    test_injector(
        "<html><head><script><!--<script></script><meta charset=utf-8></script><meta charset='utf-8'></head></html>",
        "<html><head><script><!--<script></script><meta charset=utf-8></script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // A `-->` returns to plain script data, where the next `</script>` does close the element.
    test_injector(
        "<html><head><script><!--<script>--></script><meta charset='utf-8'></head></html>",
        "<html><head><script><!--<script>--></script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // Without a `<!--` opening the escaped state, a `<script>` written in the source changes
    // nothing: the first closing tag is the one that ends the element.
    test_injector(
        "<html><head><script>var s = \"<script>\";</script><meta charset='utf-8'></head></html>",
        "<html><head><script>var s = \"<script>\";</script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
    // The double escaped state is left for good: the second closing tag ends the element.
    test_injector(
        "<html><head><script><!--<script></script></script><meta charset='utf-8'></head></html>",
        "<html><head><script><!--<script></script></script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn abruptly_closed_empty_comment() {
    // `<!-->` and `<!--->` are complete, empty comments: the `-->` may reuse the dashes of the
    // opening `<!--`, for the prescan as much as for the tokenizer, so what follows is markup.
    test_injector(
        "<html><head><!--><meta charset=utf-8></head></html>",
        "<html><head><!--><meta charset=utf-8>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><!---><meta charset=utf-8></head></html>",
        "<html><head><!---><meta charset=utf-8>{{SNIPPET}}</head></html>",
    );
    // One dash more is a comment that closes on its own dashes rather than an empty one.
    test_injector(
        "<html><head><!----><meta charset=utf-8></head></html>",
        "<html><head><!----><meta charset=utf-8>{{SNIPPET}}</head></html>",
    );
    test_injector(
        "<html><head><!--> <meta charset=utf-8> --></head></html>",
        "<html><head><!--> <meta charset=utf-8>{{SNIPPET}} --></head></html>",
    );
}

#[test]
fn a_plaintext_tag_ends_the_markup() {
    // `plaintext` switches the tokenizer to a state it never leaves: everything that follows is
    // text, so the only valid injection point left is the one found before it.
    test_injector(
        "<html><head><plaintext>hello",
        "<html><head>{{SNIPPET}}<plaintext>hello",
    );
    // Unless the text holds a declaration the prescan would honour, as it knows no more about
    // the plaintext state than about the raw text ones: injecting before it could push it out of
    // the prescan window, and there is no point past it to inject at instead.
    test_injector(
        "<html><head><plaintext><meta charset=utf-8>",
        "<html><head><plaintext><meta charset=utf-8>",
    );
    // Not even a closing tag brings the markup back.
    test_injector(
        "<html><head><plaintext></plaintext><meta charset=utf-8></head></html>",
        "<html><head><plaintext></plaintext><meta charset=utf-8></head></html>",
    );
    test_injector("<html><plaintext><head>", "<html><plaintext><head>");
    // A declaration written before the tag is still the one to stay behind.
    test_injector(
        "<html><head><meta charset='utf-8'><plaintext>",
        "<html><head><meta charset='utf-8'>{{SNIPPET}}<plaintext>",
    );
}

#[test]
fn a_frameset_ends_the_executable_markup() {
    // A script start tag is ignored in the `in frameset` insertion mode as well as in the
    // `after frameset` one, so nothing from the tag onwards can run: the point found before it is
    // the only one left, and a script placed there still runs.
    test_injector(
        "<html><head></head><frameset><frame src='a.html'></frameset></html>",
        "<html><head>{{SNIPPET}}</head><frameset><frame src='a.html'></frameset></html>",
    );
    // The prescan honours a declaration written within the frameset all the same, and the point
    // found before it would push it further into the document, so injection is declined.
    test_injector(
        "<html><head></head><frameset><meta charset=utf-8><frame src='a.html'></frameset>",
        "<html><head></head><frameset><meta charset=utf-8><frame src='a.html'></frameset>",
    );
    // A declaration written before the tag is still the one to stay behind.
    test_injector(
        "<html><head><meta charset='utf-8'></head><frameset>",
        "<html><head><meta charset='utf-8'>{{SNIPPET}}</head><frameset>",
    );
    // With no point found before it, there is nowhere left to inject.
    test_injector(
        "<html><frameset><frame></frameset>",
        "<html><frameset><frame></frameset>",
    );
}

#[test]
fn comments_within_inert_elements() {
    // A `</template>` written in a comment closes nothing, so the snippet must not be placed
    // after it: it would sit in both the comment and the template.
    test_injector(
        "<html><head><template><meta charset=utf-8><!-- > </template> --></template><meta charset='utf-8'></head>",
        "<html><head><template><meta charset=utf-8><!-- > </template> --></template><meta charset='utf-8'>{{SNIPPET}}</head>",
    );
    // A comment left unclosed within a template is one the template never closes either.
    test_injector(
        "<html><head><template><p>x</p><!-- </template>",
        "<html><head>{{SNIPPET}}<template><p>x</p><!-- </template>",
    );
}

#[test]
fn self_closing_start_tag() {
    // Browsers ignore the self-closing flag on a non-void element: `<script/>` stays in script
    // data state, so what follows is source the snippet cannot go within, up to the closing tag.
    test_injector(
        "<html><head><script/>const x = '<meta charset=utf-8>';</script></head></html>",
        "<html><head><script/>const x = '<meta charset=utf-8>';</script>{{SNIPPET}}</head></html>",
    );
    test_injector("<html><head/></html>", "<html><head/>{{SNIPPET}}</html>");
    test_injector(
        "<html><head><meta charset='utf-8'/></head></html>",
        "<html><head><meta charset='utf-8'/>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn tags_within_an_iframe_are_not_markup() {
    // An iframe holds raw text, and a snippet written there would never run. The prescan still
    // honours the declaration below, which is out of the head, so injection is declined.
    test_injector(
        "<html><head></head><body><iframe><meta charset=utf-8></iframe>",
        "<html><head></head><body><iframe><meta charset=utf-8></iframe>",
    );
    // Past the `<body>`, a `<head>` tag is ignored by the browser, and not looked for.
    test_injector(
        "<html><body><iframe>a <b>frame</b></iframe><head>",
        "<html><body><iframe>a <b>frame</b></iframe><head>",
    );
}

#[test]
fn head_in_tag_attribute() {
    test_injector(
        "<html><link foo='<head></head>' /><head></head></html>",
        "<html><link foo='<head></head>' /><head>{{SNIPPET}}</head></html>",
    );
}

#[test]
fn no_head_or_meta() {
    test_injector("<html></html>", "<html></html>");
}

#[test]
fn casing() {
    test_injector("<HeAd></head>", "<HeAd>{{SNIPPET}}</head>");
    test_injector(
        "<HEAD><Meta charset='UtF-8'> ",
        "<HEAD><Meta charset='UtF-8'>{{SNIPPET}} ",
    );
}

#[test]
fn spaces() {
    test_injector(" \n<head>def", " \n<head>{{SNIPPET}}def");
    test_injector("<head >def", "<head >{{SNIPPET}}def");
    test_injector("\t<head\n>def", "\t<head\n>{{SNIPPET}}def");
    test_injector("<head> def", "<head>{{SNIPPET}} def");
    // Text before it closes the head the browser opens for it: the tag is ignored then.
    test_injector("abc <head>def", "abc <head>def");
}

mod no_supported_cases {
    use super::*;

    #[test]
    fn malformed_html() {
        // In case of malformed HTML we won't inject
        test_injector(
            "<html><foo <head ></head></html>",
            "<html><foo <head ></head></html>",
        );
    }
}

fn test_injector(input: &str, expected: &str) {
    let mut input_bytes: Vec<u8> = input.as_bytes().to_vec();
    // Only a `<head>` tag is walked from: where the head closes without one is the injector's.
    let head = HeadScanner::new()
        .scan(&input_bytes)
        .filter(|head| return !head.breaks);
    if let Some(Placement::At(index)) =
        head.map(|head| return find_injection_point(input.as_bytes(), head.end, true))
    {
        input_bytes.splice(index..index, b"{{SNIPPET}}".iter().copied());
    }
    let result = String::from_utf8(input_bytes).expect("Valid UTF-8");
    assert_eq!(result, expected);
}

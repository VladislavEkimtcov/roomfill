package io.github.vladislavekimtcov.roomfill;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** The link behind the dashboard's QR code: http://10.0.0.15:47621/?t=token, or roomfill:// from the page's button. */
final class Link {
    private static final Pattern FORM =
            Pattern.compile("(?:http|roomfill)://(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3}):(\\d{1,5})/?\\?t=([0-9a-f]{32,64})");

    final String host;
    final int port;
    final String token;

    Link(String host, int port, String token) {
        this.host = host;
        this.port = port;
        this.token = token;
    }

    /** null unless it is whole and points at a home network: any web page can send the app a roomfill:// link. */
    static Link parse(String s) {
        Matcher m = FORM.matcher(s == null ? "" : s.trim());
        if (!m.matches()) return null;
        int[] n = new int[5];
        for (int i = 0; i < 5; i++) n[i] = Integer.parseInt(m.group(i + 1));
        for (int i = 0; i < 4; i++) if (n[i] > 255) return null;
        boolean home = n[0] == 10 || (n[0] == 192 && n[1] == 168) || (n[0] == 172 && n[1] >= 16 && n[1] <= 31);
        if (!home || n[4] < 1 || n[4] > 65535) return null;
        return new Link(n[0] + "." + n[1] + "." + n[2] + "." + n[3], n[4], m.group(6));
    }

    String origin() {
        return "http://" + host + ":" + port;
    }

    String page() {
        return origin() + "/?t=" + token;
    }

    /** The key in the answer to POST /api/pair, or null. */
    static String key(String json) {
        Matcher m = Pattern.compile("\"key\":\"([0-9a-f]{64})\"").matcher(json == null ? "" : json);
        return m.find() ? m.group(1) : null;
    }
}

package io.github.vladislavekimtcov.roomfill;

public final class HostTest {
    private static int bad;

    private static void check(String what, boolean ok) {
        System.out.println((ok ? "PASS  " : "FAIL  ") + what);
        if (!ok) bad++;
    }

    public static void main(String[] a) {
        String t = "0123456789abcdef0123456789abcdef";
        Link l = Link.parse(" http://10.0.0.15:47621/?t=" + t + "\n");
        check("the QR code's link", l != null && l.host.equals("10.0.0.15") && l.port == 47621 && l.token.equals(t) && l.page().equals("http://10.0.0.15:47621/?t=" + t));
        check("the page's button", Link.parse("roomfill://192.168.1.2:80/?t=" + t) != null && Link.parse("roomfill://172.16.0.1:80?t=" + t) != null);
        String[] no = {null, "", "http://10.0.0.15:47621/", "http://8.8.8.8:80/?t=" + t, "http://172.32.0.1:80/?t=" + t, "http://10.0.0.999:80/?t=" + t,
            "http://10.0.0.15:0/?t=" + t, "http://10.0.0.15:70000/?t=" + t, "https://10.0.0.15:80/?t=" + t, "http://10.0.0.15:80/?t=abc",
            "http://10.0.0.15:80@evil.example/?t=" + t, "http://10.0.0.15:80/?t=" + t + "&x=1", "http://10.0.0.15.evil.example:80/?t=" + t};
        for (String s : no) check("refused: " + s, Link.parse(s) == null);
        check("the key in the answer", (t + t).equals(Link.key("{\"ok\":true,\"key\":\"" + t + t + "\"}")) && Link.key("{\"ok\":false}") == null && Link.key(null) == null);
        System.out.println(bad == 0 ? "ALL PASSED" : bad + " FAILED");
        System.exit(bad == 0 ? 0 : 1);
    }
}

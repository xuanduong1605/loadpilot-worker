import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.Set;

/** Runs the pinned platform verifier in one warm JVM, especially for live CLOCK capture. */
public final class RuntimeVerifierBridge {
    public static void main(String[] args) throws Exception {
        if (args.length != 2) throw new IllegalArgumentException("Expected private directory and signing key");
        Path directory = Path.of(args[0]);
        var command = Class.forName("dev.loadpilot.integrations.k6.RuntimeProbeCommand")
                .getMethod("run", String[].class, PrintStream.class, PrintStream.class);
        try (var input = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8))) {
            System.out.println("ready");
            for (String line; (line = input.readLine()) != null;) {
                String[] request = line.split("\t", -1);
                var output = new ByteArrayOutputStream();
                int status = 2;
                try (var result = new PrintStream(output, true, StandardCharsets.UTF_8);
                     var errors = new PrintStream(java.io.OutputStream.nullOutputStream())) {
                    if (request.length == 1 && Set.of("begin", "publish").contains(request[0])
                            || request.length == 3 && Set.of("prepare", "capture").contains(request[0])
                            && request[1].equals("loadpilot-worker") && request[2].matches("[A-Z_]+")) {
                        var parameters = new ArrayList<>(List.of(request[0], directory.resolve("scope.json").toString(),
                                directory.resolve("material.json").toString(), args[1]));
                        if (request.length == 3) parameters.addAll(List.of(request[1], request[2]));
                        status = (Integer) command.invoke(null, parameters.toArray(String[]::new), result, errors);
                    }
                }
                System.out.println(status + "\t" + Base64.getEncoder().encodeToString(output.toByteArray()));
            }
        }
    }
}

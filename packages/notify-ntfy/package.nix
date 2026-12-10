{ curl, writeShellApplication }:

writeShellApplication {
  name = "notify-ntfy";
  runtimeInputs = [ curl ];
  text = builtins.readFile ./notify-ntfy.sh;
}

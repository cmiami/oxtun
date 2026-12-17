// Shell completion scripts, generated from the command table.

import Foundation
import OxtunKit

enum Completions {
    static func script(for shell: String) -> String {
        switch shell {
        case "zsh": return zsh
        case "bash": return bash
        default: return fish
        }
    }

    private static let command = OxtunProduct.commandName

    private static var visible: [CommandSpec] { CommandTable.commands.filter { !$0.hidden } }

    private static func names(_ completion: CommandSpec.Completion) -> [String] {
        visible.filter { $0.completion == completion }.flatMap { [$0.name] + $0.aliases }
    }

    private static var zsh: String {
        let describe = visible.map { "    '\($0.name):\($0.summary.replacingOccurrences(of: "'", with: ""))'" }
            .joined(separator: "\n")
        let optionCases = visible.filter { !$0.options.isEmpty }.map { spec in
            let entries = spec.options.map { option -> String in
                let suffix = option.value == .none ? "" : "="
                return "'\(option.name)\(suffix)[\(option.help)]'"
            }.joined(separator: " ")
            return "        \(([spec.name] + spec.aliases).joined(separator: "|"))) opts+=(\(entries)) ;;"
        }.joined(separator: "\n")
        let globals = CommandTable.globalOptions.map { "'\($0.name)[\($0.help)]'" }.joined(separator: " ")

        return #"""
        #compdef \#(command)
        # Install: \#(command) completions zsh > "${fpath[1]}/_\#(command)"

        # Tunnel names are data: read one per line and handed over as an array,
        # never placed where the shell would expand or split them.
        _\#(command)_names() {
          local name
          local -a tunnels
          while IFS= read -r name; do
            [[ -n $name ]] && tunnels+=("$name")
          done < <(command \#(command) __names 2>/dev/null)
          (( $#tunnels )) && compadd -a -- tunnels
        }

        _\#(command)() {
          local -a commands opts
          commands=(
        \#(describe)
          )
          opts=(\#(globals))

          # The command is the first word that is not an option: global options may come first.
          local cmd=${${words[2,CURRENT-1]:#-*}[1]}
          if [[ -z $cmd ]]; then
            _describe -t commands '\#(command) command' commands
            _arguments $opts
            return
          fi

          case $cmd in
        \#(optionCases)
          esac

          if [[ $words[CURRENT] == -* ]]; then
            _arguments $opts
            return
          fi

          case $cmd in
            \#(names(.tunnel).joined(separator: "|")))
              _\#(command)_names ;;
            \#(names(.file).joined(separator: "|")))
              _files ;;
            \#(names(.shell).joined(separator: "|")))
              compadd zsh bash fish ;;
            help)
              compadd ${commands%%:*} ;;
          esac
        }

        _\#(command) "$@"

        """#
    }

    private static var bash: String {
        let optionCases = visible.filter { !$0.options.isEmpty }.map { spec in
            let entries = spec.options.map { $0.name + ($0.value == .none ? "" : "=") }.joined(separator: " ")
            return "    \(([spec.name] + spec.aliases).joined(separator: "|"))) opts=\"$opts \(entries)\" ;;"
        }.joined(separator: "\n")

        return #"""
        # Install: \#(command) completions bash > /usr/local/etc/bash_completion.d/\#(command)
        # (or source the output from ~/.bashrc)

        # Tunnel names are data: read one per line and compared as plain text.
        # They never go through a word list, which the shell would expand.
        _\#(command)_names() {
          local name
          while IFS= read -r name; do
            [[ -n $name && $name == "$1"* ]] && COMPREPLY[${#COMPREPLY[@]}]=$name
          done < <(command \#(command) __names 2>/dev/null)
        }

        _\#(command)() {
          local cur="${COMP_WORDS[COMP_CWORD]}"
          local command="" i
          local commands="\#(visible.map(\.name).joined(separator: " "))"
          local opts="\#(CommandTable.globalOptions.map(\.name).joined(separator: " "))"
          COMPREPLY=()

          # The command is the first word that is not an option: global options may come first.
          for (( i = 1; i < COMP_CWORD; i++ )); do
            [[ ${COMP_WORDS[i]} != -* ]] && { command=${COMP_WORDS[i]}; break; }
          done
          if [[ -z $command ]]; then
            COMPREPLY=($(compgen -W "$commands $opts" -- "$cur"))
            return
          fi

          case "$command" in
        \#(optionCases)
          esac

          if [[ $cur == -* ]]; then
            COMPREPLY=($(compgen -W "$opts" -- "$cur"))
            [[ ${COMPREPLY[0]} == *= ]] && compopt -o nospace 2>/dev/null
            return
          fi

          case "$command" in
            \#(names(.tunnel).joined(separator: "|")))
              # No file names here, where the shell allows saying so (bash 4 and later).
              compopt +o default 2>/dev/null
              _\#(command)_names "$cur" ;;
            \#(names(.file).joined(separator: "|")))
              # Left empty on purpose: the shell's own file completion takes over
              # (see -o default below) and gets spaces and quoting right.
              ;;
            \#(names(.shell).joined(separator: "|")))
              COMPREPLY=($(compgen -W "zsh bash fish" -- "$cur")) ;;
            help)
              COMPREPLY=($(compgen -W "$commands" -- "$cur")) ;;
          esac
        }

        complete -o filenames -o default -F _\#(command) \#(command)

        """#
    }

    private static var fish: String {
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "\\'") + "'" }
        func seen(_ names: [String]) -> String { "__fish_seen_subcommand_from \(names.joined(separator: " "))" }

        var lines = [
            "# Install: \(command) completions fish > ~/.config/fish/completions/\(command).fish",
            "",
            "complete -c \(command) -f",
        ]
        let all = visible.flatMap { [$0.name] + $0.aliases }
        for spec in visible {
            lines.append("complete -c \(command) -n \(quote("not " + seen(all))) -a \(spec.name) -d \(quote(spec.summary))")
        }
        for option in CommandTable.globalOptions {
            let short = option.short.map { " -s \($0.dropFirst())" } ?? ""
            lines.append("complete -c \(command) -l \(option.name.dropFirst(2))\(short) -d \(quote(option.help))")
        }
        for spec in visible {
            for option in spec.options {
                let short = option.short.map { " -s \($0.dropFirst())" } ?? ""
                // -x would make fish insist on a value, which --wait does not need.
                let value: String
                switch option.value {
                case .required: value = " -x"
                case .none, .optional: value = ""
                }
                lines.append("complete -c \(command) -n \(quote(seen([spec.name] + spec.aliases))) "
                    + "-l \(option.name.dropFirst(2))\(short)\(value) -d \(quote(option.help))")
            }
        }
        lines.append("complete -c \(command) -n \(quote(seen(names(.tunnel)))) -a '(\(command) __names 2>/dev/null)'")
        lines.append("complete -c \(command) -n \(quote(seen(names(.file)))) -F")
        lines.append("complete -c \(command) -n \(quote(seen(names(.shell)))) -a 'zsh bash fish'")
        lines.append("complete -c \(command) -n \(quote(seen(["help"]))) -a \(quote(visible.map(\.name).joined(separator: " ")))")
        return lines.joined(separator: "\n") + "\n"
    }
}

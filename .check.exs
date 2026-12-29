# Advisories in third-party packages are reported without failing the gate.
advisory = fn command ->
  ["sh", "-c", "#{command} || echo 'warning: #{command} reported advisories or could not finish'"]
end

sobelow_command = "mix run tools/check_sobelow.exs"

[
  parallel: false,
  skipped: false,
  tools: [
    {:deps_get, command: "mix deps.get"},
    {:compiler, command: "mix compile --warnings-as-errors"},
    {:c_compile, command: "make -C c_src", enabled: File.dir?("c_src")},
    {:c_test, command: "make -C c_src test", enabled: File.dir?("c_src")},
    {:formatter, command: "mix format --check-formatted"},
    {:c_format_check,
     command: "make -C c_src format-check",
     enabled: File.dir?("c_src") and System.find_executable("clang-format") != nil},
    {:rust_fmt,
     command: "cargo fmt --check",
     cd: "native/ex_maude_nif",
     enabled: File.dir?("native/ex_maude_nif") and System.find_executable("cargo") != nil},
    {:credo, command: "mix credo --strict"},
    {:sobelow, command: sobelow_command},
    {:c_lint,
     command: "make -C c_src lint",
     enabled: File.dir?("c_src") and System.find_executable("clang-tidy") != nil},
    {:rust_clippy,
     command: "cargo clippy --lib -- -D warnings",
     cd: "native/ex_maude_nif",
     enabled: File.dir?("native/ex_maude_nif") and System.find_executable("cargo") != nil},
    {:rust_test,
     command: "cargo test --locked",
     cd: "native/ex_maude_nif",
     enabled: File.dir?("native/ex_maude_nif")},
    # BEAM supplies the NIF symbols; test_nif exercises it inside the VM.
    {:rust_build,
     command: "cargo build --locked --release",
     cd: "native/ex_maude_nif",
     enabled: File.dir?("native/ex_maude_nif")},
    {:rust_audit,
     command: advisory.("cargo audit"),
     cd: "native/ex_maude_nif",
     enabled: File.dir?("native/ex_maude_nif")},
    {:mix_audit, command: advisory.("mix deps.audit")},
    {:hex_audit, command: advisory.("mix hex.audit")},
    {:dialyzer, command: "mix dialyzer"},
    {:doctor, command: "mix doctor --summary --raise"},
    {:ex_doc, command: ["sh", "-c", "mix docs --warnings-as-errors --formatter html >/dev/null"]},
    {:benchmark_regressions,
     command: "mix test --include benchmark test/ex_maude/benchmark_regression_test.exs"},
    {:port_framing,
     command:
       "mix test --include integration test/ex_maude/backend/port_prompt_model_test.exs test/ex_maude/backend/port_test.exs"},
    {:search_cancellation, command: "mix run tools/check_search_cancellation.exs"},
    {:search_paths, command: "mix run tools/check_search_paths.exs"},
    {:search_echo, command: "mix run tools/check_search_echo.exs"},
    {:search_budget, command: "mix run tools/check_search_budget.exs"},
    {:search_preparation, command: "mix run tools/check_search_preparation.exs"},
    {:search_version, command: "mix run tools/check_search_version.exs"},
    {:ex_unit, command: "mix test --cover"},
    {:test_nif, command: "mix test.nif"},
    {:test_cnode, command: "mix test.cnode", enabled: File.dir?("c_src")},
    # After test_nif, which builds the NIF these runs use.
    {:test_stress, command: "mix test.stress"}
  ]
]

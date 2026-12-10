# Source of truth for Formula/helpers.rb in jindrichskupa/homebrew-tap.
# The `tap` job in .github/workflows/release.yml copies it there on every tag,
# rewriting url and sha256. Edit it here, not in the tap.
class Helpers < Formula
  desc "Modular bash/zsh shell helpers for Git, GitLab, AWS, Kubernetes, and Terraform"
  homepage "https://github.com/jindrichskupa/helpers"
  url "https://github.com/jindrichskupa/helpers/archive/refs/tags/v0.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "MIT"
  head "https://github.com/jindrichskupa/helpers.git", branch: "master"

  depends_on "fzf"
  depends_on "jq"

  def install
    prefix.install "init.sh", "config.example.sh", "lib", "modules", "completions"
    zsh_completion.install_symlink Dir[prefix/"completions/_*"]
    bin.install Dir["bin/*"] if Dir.exist?("bin") && !Dir.empty?("bin")
    doc.install "README.md"
  end

  def caveats
    <<~EOS
      Add to your ~/.zshrc or ~/.bashrc:

        source #{opt_prefix}/init.sh

      Then initialize your local configuration (~/.config/helpers/config.sh):

        helpers config init
        helpers config

      Optional tools used by specific modules:
        - gitlab.sh    : glab
        - aws.sh       : awscli, libpq (psql), session-manager-plugin
        - k8s.sh       : kubectl
        - terraform.sh : terraform or opentofu
    EOS
  end

  test do
    ENV["HELPERS_CONFIG_DIR"] = testpath/"config"

    system "bash", "-n", "#{prefix}/init.sh"
    bash_out = shell_output("bash -c 'source #{prefix}/init.sh && helpers list'")
    assert_match "gl_token", bash_out
    assert_match "awspsql", bash_out

    if which("zsh")
      system "zsh", "-n", "#{prefix}/init.sh"
      zsh_out = shell_output("zsh -f -c 'source #{prefix}/init.sh && helpers list'")
      assert_match "gl_token", zsh_out
      assert_match "git_clean_worktrees", zsh_out
    end

    system "bash", "-c", "source #{prefix}/init.sh && helpers config init"
    assert_predicate testpath/"config/config.sh", :exist?,
                     "helpers config init should create config.sh in HELPERS_CONFIG_DIR"
  end
end

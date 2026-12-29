// SPDX-License-Identifier: MIT

/** Every action this repository's release workflows use, by name: a pin bump is one edit. */
export const PIN = {
  attest: "actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8",
  checkout: "actions/checkout@34e114876b0b11c390a56381ad16ebd13914f8d5",
  cratesAuth: "rust-lang/crates-io-auth-action@c6f97d42243bad5fab37ca0427f495c86d5b1a18",
  dagger: "dagger/dagger-for-github@27b130bf0f79a7f6fbbbe0fbca6760dc9bb40a77",
  download: "actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093",
  githubScript: "actions/github-script@f28e40c7f34bde8b3046d885e986cb6290c5673b",
  nugetLogin: "NuGet/login@8d196754b4036150537f80ac539e15c2f1028841",
  pnpm: "pnpm/action-setup@b906affcce14559ad1aafd4ab0e942779e9f58b1",
  pypiPublish: "pypa/gh-action-pypi-publish@dc37677b2e1c63e2034f94d8a5b11f265b73ba33",
  setupDart: "dart-lang/setup-dart@6afc89df92d6eb3834022f73cd65adc8cdfcb92d",
  setupDeno: "denoland/setup-deno@667a34cdef165d8d2b2e98dde39547c9daac7282",
  setupBeam: "erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124",
  setupDotnet: "actions/setup-dotnet@a98b56852c35b8e3190ac28c8c2271da59106c68",
  setupGo: "actions/setup-go@b7ad1dad31e06c5925ef5d2fc7ad053ef454303e",
  setupJava: "actions/setup-java@de7274f081f381c8f8158605e0321c36c376e2e6",
  setupNode: "actions/setup-node@49933ea5288caeca8642d1e84afbd3f7d6820020",
  setupRuby: "ruby/setup-ruby@651ff0d62c5c79bed6d53ec518387aae20e72c1a",
  setupUv: "astral-sh/setup-uv@1c37ad07a6a961277cf70c0d37d6f313000f5884",
  upload: "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02",
};

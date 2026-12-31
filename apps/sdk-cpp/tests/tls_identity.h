// SPDX-License-Identifier: MIT
#ifndef CONFEATURE_TESTS_TLS_IDENTITY_H_
#define CONFEATURE_TESTS_TLS_IDENTITY_H_

// The certificate an https test server presents, and how a fetcher under test
// trusts it. Generated in memory for each run, so no key is ever committed.

#include <curl/curl.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <unistd.h>

#include <cstdlib>
#include <filesystem>
#include <memory>
#include <stdexcept>
#include <string>
#include <system_error>

#include "internal/config_fetcher.h"

namespace confeature::tests {

// A self-signed certificate for 127.0.0.1, valid for one day.
class TlsIdentity {
 public:
  static const TlsIdentity& shared() {
    static const TlsIdentity identity;
    return identity;
  }

  ~TlsIdentity() {
    std::error_code ignored;
    std::filesystem::remove(caFile_, ignored);
  }

  TlsIdentity(const TlsIdentity&) = delete;
  TlsIdentity& operator=(const TlsIdentity&) = delete;

  // The context an https server accepts connections with.
  SSL_CTX* serverContext() const { return context_.get(); }

  // The PEM file a client trusts to accept this certificate.
  const std::string& caFile() const { return caFile_; }

 private:
  template <auto Free>
  struct Release {
    template <typename T>
    void operator()(T* object) const {
      Free(object);
    }
  };
  using Key = std::unique_ptr<EVP_PKEY, Release<EVP_PKEY_free>>;
  using Certificate = std::unique_ptr<X509, Release<X509_free>>;

  TlsIdentity() {
    const Key key(EVP_EC_gen("P-256"));
    need(key != nullptr, "generate a key");
    const Certificate certificate = selfSign(key.get());
    context_.reset(SSL_CTX_new(TLS_server_method()));
    need(context_ != nullptr && SSL_CTX_use_certificate(context_.get(), certificate.get()) == 1 &&
             SSL_CTX_use_PrivateKey(context_.get(), key.get()) == 1,
         "build the server context");
    writeCaFile(certificate.get());
  }

  static void need(bool ok, const char* step) {
    if (!ok) {
      throw std::runtime_error(std::string("test TLS identity: could not ") + step);
    }
  }

  static Certificate selfSign(EVP_PKEY* key) {
    Certificate certificate(X509_new());
    X509* cert = certificate.get();
    need(cert != nullptr && X509_set_version(cert, X509_VERSION_3) == 1 &&
             ASN1_INTEGER_set(X509_get_serialNumber(cert), 1) == 1 &&
             X509_gmtime_adj(X509_getm_notBefore(cert), -3600) != nullptr &&
             X509_gmtime_adj(X509_getm_notAfter(cert), 24L * 3600) != nullptr &&
             X509_set_pubkey(cert, key) == 1,
         "fill the certificate");
    X509_NAME* name = X509_get_subject_name(cert);
    const std::string commonName = "confeature test origin";
    need(X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,
                                    reinterpret_cast<const unsigned char*>(commonName.c_str()), -1,
                                    -1, 0) == 1 &&
             X509_set_issuer_name(cert, name) == 1,
         "name the certificate");
    addExtension(cert, NID_basic_constraints, "critical,CA:TRUE");
    addExtension(cert, NID_subject_alt_name, "IP:127.0.0.1");
    need(X509_sign(cert, key, EVP_sha256()) > 0, "sign the certificate");
    return certificate;
  }

  static void addExtension(X509* cert, int nid, const char* value) {
    const std::unique_ptr<X509_EXTENSION, Release<X509_EXTENSION_free>> extension(
        X509V3_EXT_conf_nid(nullptr, nullptr, nid, value));
    need(extension != nullptr && X509_add_ext(cert, extension.get(), -1) == 1, "add an extension");
  }

  void writeCaFile(X509* cert) {
    std::string path = (std::filesystem::temp_directory_path() / "confeature-ca-XXXXXX").string();
    const int descriptor = ::mkstemp(path.data());
    need(descriptor >= 0, "create the CA file");
    caFile_ = path;
    const std::unique_ptr<BIO, Release<BIO_free_all>> out(BIO_new_fd(descriptor, BIO_CLOSE));
    need(out != nullptr && PEM_write_bio_X509(out.get(), cert) == 1, "write the CA file");
  }

  std::unique_ptr<SSL_CTX, Release<SSL_CTX_free>> context_;
  std::string caFile_;
};

// A `RedirectProtocolSetter` for a fetcher that must reach an https test
// server: it adds the test certificate to the transfer, then applies the
// production redirect restriction unchanged.
inline CURLcode trustTestIdentity(CURL* curl, const char* protocols) {
  const CURLcode trusted =
      curl_easy_setopt(curl, CURLOPT_CAINFO, TlsIdentity::shared().caFile().c_str());
  return trusted == CURLE_OK ? confeature::internal::setRedirectProtocols(curl, protocols)
                             : trusted;
}

}  // namespace confeature::tests

#endif  // CONFEATURE_TESTS_TLS_IDENTITY_H_

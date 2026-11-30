# frozen_string_literal: true

module Utils
  class PdfGenerator < BaseService
    Result = BaseResult[:io]

    include ActiveSupport::NumberHelper

    SANDBOX_NOTICES = {
      "Invoice" => "invoice",
      "CreditNote" => "credit_note",
      "PaymentReceipt" => "payment_receipt"
    }.freeze

    def initialize(template:, context:, footer: "documents/footer", margin_bottom: "0.6")
      @template = template
      @context = context
      @footer = footer
      @margin_bottom = margin_bottom

      super(nil)
    end

    def call
      result.io = StringIO.new(render_pdf)
      result
    end

    def render_html
      html = Slim::Template.new(template_file).render(context)

      if sandbox?
        body_end = html.rindex("</body>") || html.length
        html.dup.insert(body_end, render_sandbox_watermark)
      else
        html
      end
    end

    private

    attr_reader :template, :context, :footer, :margin_bottom

    def template_file
      Rails.root.join("app/views/templates/#{template}.slim")
    end

    def pdf_url
      URI.join(ENV["LAGO_PDF_URL"], "/forms/chromium/convert/html").to_s
    end

    def render_pdf
      http_client = LagoHttpClient::Client.new(pdf_url, read_timeout: 300, retry_on_transient_errors: true)

      response = http_client.post_multipart_file(
        file1: prepare_http_files(render_html, "text/html", "index.html"),
        file2: prepare_http_files(
          File.read(Rails.root.join("public/assets/images/", SlimHelper::PDF_LOGO_FILENAME)),
          "image/png",
          SlimHelper::PDF_LOGO_FILENAME
        ),
        file3: prepare_http_files(render_footer, "text/html", "footer.html"),
        scale: "1.28",
        marginTop: "0.42",
        marginBottom: margin_bottom,
        marginLeft: "0.42",
        marginRight: "0.42"
      )

      response.body.force_encoding("UTF-8")
    end

    # The watermark follows the organization of the document when the PDF is rendered, for every template.
    # A document without one fails rather than risk a sandbox PDF without its watermark.
    def sandbox?
      organization = context.organization || raise(ArgumentError, "PDF context has no organization")
      organization.sandbox?
    end

    def render_sandbox_watermark
      notice_key = SANDBOX_NOTICES.fetch(context.class.name, "document")
      notice = I18n.t("document.sandbox_watermark.not_valid.#{notice_key}")

      SlimHelper.render("templates/_sandbox_watermark", context, notice:)
    end

    def render_footer
      SlimHelper.render("templates/#{footer}", context)
    end

    def prepare_http_files(content, type, name)
      UploadIO.new(StringIO.new(content), type, name)
    end
  end
end

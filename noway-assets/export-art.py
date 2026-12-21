from pathlib import Path

from playwright.sync_api import sync_playwright


def main():
    artwork_sizes = {"header": (3840, 1646), "search": (1920, 1280), "shot": (1320, 2868)}
    output = Path(__file__).resolve().parent
    with sync_playwright() as playwright:
        browser = playwright.webkit.launch()
        page = browser.new_page()
        for kind, (width, height) in artwork_sizes.items():
            for language in ("en", "ru"):
                page.set_viewport_size({"width": width, "height": height})
                page.goto("http://127.0.0.1:8765/noway.html", wait_until="load")
                artwork = page.locator(f"#art-{kind}-{language}")
                bounds = artwork.evaluate("""async (artwork, width) => {
                  for (const stylesheet of document.body.querySelectorAll('link[rel=stylesheet]')) {
                    document.head.append(stylesheet);
                  }
                  const figure = artwork.parentElement;
                  document.body.replaceChildren(figure);
                  document.body.style.cssText = 'margin:0; max-width:none';
                  figure.style.cssText += `;margin:0;max-width:none;width:${width}px`;
                  figure.querySelector('figcaption').hidden = true;
                  artwork.style.borderRadius = '0';
                  await document.fonts.ready;
                  await Promise.all([...artwork.querySelectorAll('img')].map(image => image.decode()));
                  return artwork.getBoundingClientRect().toJSON();
                }""", width)
                assert (bounds["x"], bounds["y"], bounds["width"], bounds["height"]) == (0, 0, width, height), bounds
                assert artwork.evaluate("""artwork => {
                  const frame = artwork.getBoundingClientRect();
                  const caption = artwork.querySelector('.store-copy').getBoundingClientRect();
                  return [...artwork.querySelectorAll('.store-phones img')].every(image => {
                    const phone = image.getBoundingClientRect();
                    return phone.top >= frame.top && phone.bottom <= frame.bottom
                      && phone.right <= frame.right && phone.left >= frame.left
                      && (phone.left >= caption.right || phone.top >= caption.bottom);
                  });
                }"""), (kind, language)
                path = output / f"{kind}-{language}-html.png"
                artwork.screenshot(path=path, scale="css")
                print(path.name, width, height)
        browser.close()


if __name__ == "__main__":
    main()

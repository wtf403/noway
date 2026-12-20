# Offline globe assets
Made with Natural Earth. Natural Earth raster and vector data are in the public domain: https://www.naturalearthdata.com/about/terms-of-use/.
The four styled RGB globe textures combine [Natural Earth vectors v5.1.2](https://github.com/nvkelso/natural-earth-vector/tree/v5.1.2/geojson) with [Natural Earth shaded relief SR_50M v2.0.0](https://naturalearth.s3.amazonaws.com/50m_raster/SR_50M.zip). The land mask is generated from the land polygons. No MapKit imagery, original capture, or legacy earth_color.png is needed. Detail is 4096 × 2048; previews are 384 × 192.
## Source SHA-256
```
ff810f5f2747463fd8ffa612b23e5f5e5d593a345218976872b6749610976ab7  data/SR_50M.zip
2faac4f6b34386f3d21b6e018cf151f241f00e5c936d44dd17d7d9bfb147fa48  data/ne_50m_admin_0_boundary_lines_land.geojson
c7a097b4b8e0d360dc82c90ab20c34b78aa5939a5ec8ab157c18945938e9c0a7  data/ne_50m_glaciated_areas.geojson
d350b75978b26fe839b797c2c529b2fb8f47fb3983c03f4964e36d5df9378a52  data/ne_50m_lakes.geojson
e874b27a51d146452be360cafb3cc50c86001074a67d534113e6534682f9826b  data/ne_50m_land.geojson
f286e0ce978fde999ca2d7a78c764be08542e19b63cded52b05c12d5173ccc51  data/ne_50m_rivers_lake_centerlines.geojson

```
## Output SHA-256
```
e3b3210271acba647a3d2e492869c49e26992345a2d8fd3b4f5266925f168c38  swift/App/NowayGlobe/earth_detail.png
e9910e7d6e04c8a837e1b4cd1d79a278d9ad5bdc9a8e7aa7a9eba8cf314ff07d  swift/App/NowayGlobe/earth_detail_light.png
bf2dccfcfa9f4724430326a0a32def71c5c191f4e974129106fb05499e56f24d  swift/App/NowayGlobe/earth_preview.png
fa6450b0478151c43eaf5d47f1e61bf6b798c77b47b799f6b32aad08d413e423  swift/App/NowayGlobe/earth_preview_light.png
```

import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";
import { extractData, parsePriceValue, validGtin, validateUrl } from "../supabase/functions/universal-product-extractor/extraction-core.ts";
const fixtureDir = path.join(path.dirname(fileURLToPath(import.meta.url)), "fixtures");
async function loadFixture(page: any, name: string): Promise<string> {
  const html = await readFile(path.join(fixtureDir,name),"utf8");
  await page.setContent(html,{waitUntil:"domcontentloaded"});
  return page.content();
}
test("extracts verified product fields from Schema.org Product JSON-LD",async ({page})=>{
  const html=await loadFixture(page,"product-jsonld.html");
  const result=extractData(html,new URL("https://fixture.example/product/dove-original-90g"));
  expect(result.fields).toMatchObject({name:"Jabón Dove Original 90 g",brand:"Dove",category:"Higiene",subcategory:"Jabones Y Ducha",ean:"7791293046877",image_url:"https://cdn.fixture.example/dove-original-90g.jpg",price:1234.56,currency:"ARS"});
  expect(result.evidence.ean).toMatchObject({method:"json_ld_or_embedded_product",confidence:0.98});
});
test("extracts visible labelled EAN and filters generic/product breadcrumbs",async ({page})=>{
  const html=await loadFixture(page,"product-visible-ean-breadcrumbs.html");
  const result=extractData(html,new URL("https://fixture.example/producto/rexona-aloe-90g"));
  expect(result.fields.ean).toBe("7791293046877");
  expect(["visible_labelled_barcode","visible_labelled_sku_gtin"]).toContain(result.evidence.ean.method);
  expect(result.fields.name).toBe("Jabón Rexona Antibacterial Aloe 90 g");
  expect(result.fields.category).toBe("Higiene");
  expect(result.fields.subcategory).toBe("Jabones Y Ducha");
});
test("extracts a GTIN from a JavaScript product variable with script provenance",async ({page})=>{
  const html=await loadFixture(page,"product-script-gtin.html");
  const result=extractData(html,new URL("https://fixture.example/producto/7791293046877-dove-original"));
  expect(result.fields.ean).toBe("7791293046877");
  expect(result.evidence.ean.method).toBe("script_variable");
});

test("keeps HTML data-attribute GTIN provenance distinct from script and visible text", async ({page})=>{
  const html=await loadFixture(page,"product-data-gtin-attribute.html");
  const result=extractData(html,new URL("https://fixture.example/producto/dove-original-90g"));
  expect(result.fields.ean).toBe("7791293046877");
  expect(result.evidence.ean.method).toBe("html_attribute_identifier");
});


test("extracts category and subcategory from explicitly marked VTEX HTML breadcrumbs",async ({page})=>{
  const html=await loadFixture(page,"product-vtex-html-breadcrumbs.html");
  const result=extractData(html,new URL("https://fixture.example/botella-c-shaker-ball-neg-33052/p"));
  expect(result.fields.name).toBe("BOTELLA C/SHAKER BALL NEG");
  expect(result.fields.category).toBe("Bazar");
  expect(result.fields.subcategory).toBe("Baldes y herméticos");
  expect(result.evidence.category).toMatchObject({method:"html_breadcrumbs",confidence:0.86});
  expect(result.evidence.subcategory).toMatchObject({method:"html_breadcrumbs",confidence:0.86});
});

test("does not infer category from unrelated primary navigation links",async ({page})=>{
  const html=await loadFixture(page,"product-unrelated-navigation.html");
  const result=extractData(html,new URL("https://fixture.example/producto/example-123/p"));
  expect(result.fields.category).toBe("");
  expect(result.fields.subcategory).toBe("");
  expect(result.evidence.category).toBeUndefined();
  expect(result.evidence.subcategory).toBeUndefined();
});

test("prefers Schema.org BreadcrumbList over conflicting HTML breadcrumbs",async ({page})=>{
  const html=await loadFixture(page,"product-schema-breadcrumbs-precedence.html");
  const result=extractData(html,new URL("https://fixture.example/producto/dove-original-90g"));
  expect(result.fields.category).toBe("Higiene");
  expect(result.fields.subcategory).toBe("Jabones Y Ducha");
  expect(result.evidence.category.method).toBe("schema_breadcrumbs");
  expect(result.evidence.subcategory.method).toBe("schema_breadcrumbs");
});

test("does not infer a product from generic breadcrumb-only Schema.org data",async ({page})=>{
  const html=await loadFixture(page,"generic-breadcrumbs.html");
  const result=extractData(html,new URL("https://fixture.example/productos"));
  expect(result.fields.ean).toBe("");
  expect(result.fields.brand).toBe("");
  expect(result.fields.price).toBeNull();
  expect(result.evidence.ean).toBeUndefined();
});
test("accepts checksum-valid GTINs and rejects altered check digits",()=>{
  expect(validGtin("7791293046877")).toBe("7791293046877");
  expect(validGtin("7791293046878")).toBe("");
});
test("normalizes locale prices and rejects ambiguous price ranges",()=>{
  expect(parsePriceValue("1.234,56","ARS")).toBe(1234.56);
  expect(parsePriceValue("1,234.56","USD")).toBe(1234.56);
  expect(parsePriceValue("Desde 1.000 - 1.200","ARS")).toBeNull();
});
test("blocks private hosts and unsupported protocols before fetching",()=>{
  expect(()=>validateUrl("http://127.0.0.1")).toThrow("private_host_not_allowed");
  expect(()=>validateUrl("http://169.254.169.254/latest/meta-data")).toThrow("private_host_not_allowed");
  expect(()=>validateUrl("file:///etc/passwd")).toThrow("unsupported_protocol");
});

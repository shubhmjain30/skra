import Foundation

/// A PDF with an outline entry for each page and a link from page 1 to the last page, written by
/// hand because PDFKit does not reliably save outlines it created itself.
func linkedPDF(pageCount: Int) -> Data {
    var objects = [
        "<</Type/Catalog/Pages 2 0 R/Outlines 4 0 R>>",
        "<</Type/Pages/Count \(pageCount)/Kids[\((0..<pageCount).map { "\(5 + $0) 0 R" }.joined(separator: " "))]>>",
        "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>",
    ]
    let contents = 5 + pageCount, outline = contents + pageCount, link = outline + pageCount
    objects.append("<</Type/Outlines/First \(outline) 0 R/Last \(link - 1) 0 R/Count \(pageCount)>>")
    for index in 0..<pageCount {
        objects.append("<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Resources<</Font<</F1 3 0 R>>>>"
            + "/Contents \(contents + index) 0 R\(index == 0 ? "/Annots[\(link) 0 R]" : "")>>")
    }
    for index in 0..<pageCount {
        let text = "BT /F1 14 Tf 72 700 Td (Page \(index + 1) text) Tj ET"
        objects.append("<</Length \(text.utf8.count)>>stream\n\(text)\nendstream")
    }
    for index in 0..<pageCount {
        objects.append("<</Title(Chapter \(index + 1))/Parent 4 0 R/Dest[\(5 + index) 0 R/XYZ 0 720 0]"
            + (index > 0 ? "/Prev \(outline + index - 1) 0 R" : "")
            + (index < pageCount - 1 ? "/Next \(outline + index + 1) 0 R" : "") + ">>")
    }
    objects.append("<</Type/Annot/Subtype/Link/Rect[72 690 172 714]/Border[0 0 0]"
        + "/Dest[\(4 + pageCount) 0 R/XYZ 0 720 0]>>")

    var pdf = "%PDF-1.4\n", offsets: [Int] = []
    for (index, object) in objects.enumerated() {
        offsets.append(pdf.utf8.count)
        pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
    }
    let xref = pdf.utf8.count
    pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
    pdf += offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
    pdf += "trailer<</Size \(objects.count + 1)/Root 1 0 R>>\nstartxref\n\(xref)\n%%EOF"
    return Data(pdf.utf8)
}

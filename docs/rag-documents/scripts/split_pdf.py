import os
from pypdf import PdfReader, PdfWriter

def split_pdf(input_path, output_dir, chunk_size=50):
    reader = PdfReader(input_path)
    total_pages = len(reader.pages)
    base_name = os.path.splitext(os.path.basename(input_path))[0]
    
    print(f"Total pages: {total_pages}")
    
    for i in range(0, total_pages, chunk_size):
        writer = PdfWriter()
        end = min(i + chunk_size, total_pages)
        
        for j in range(i, end):
            writer.add_page(reader.pages[j])
            
        output_filename = f"{base_name}_part{i//chunk_size + 1}.pdf"
        output_path = os.path.join(output_dir, output_filename)
        
        with open(output_path, "wb") as f:
            writer.write(f)
            
        print(f"Created {output_path} with pages {i} to {end-1}")

if __name__ == "__main__":
    target_file = "rag-documents/ADM_Maroa_Narrative+AoR_and_Corrective_Action_Plan+Well_Construction_Plan.pdf"
    split_pdf(target_file, "rag-documents/", chunk_size=100)

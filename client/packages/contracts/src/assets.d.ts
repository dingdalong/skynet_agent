declare module "*.css";
declare module "*.webp" {
    const src: string;
    export default src;
}
declare module "*.webp?inline" {
    const src: string;
    export default src;
}
